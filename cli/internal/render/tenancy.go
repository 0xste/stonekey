package render

import (
	"cmp"
	"crypto/sha1" //nolint:gosec // git's own hash, for a name and not for security
	"embed"
	"fmt"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"text/template"
)

//go:embed templates
var templateFiles embed.FS

// The values in them are checked before: names, and numbers of ours. So nothing needs escaping.
var templates = template.Must(template.New("").ParseFS(templateFiles, "templates/*"))

func fill(name string, data any) (string, error) {
	var b strings.Builder
	err := templates.ExecuteTemplate(&b, name, data)
	return b.String(), err
}

// deployKinds are what the chart renders, so what a tenant's deploy may contain.
var deployKinds = []kind{
	{"", "Service", "services"},
	{"", "ServiceAccount", "serviceaccounts"},
	{"apps", "Deployment", "deployments"},
	{"autoscaling", "HorizontalPodAutoscaler", "horizontalpodautoscalers"},
	{"externaldns.k8s.io", "DNSEndpoint", "dnsendpoints"},
	{"gateway.envoyproxy.io", "BackendTrafficPolicy", "backendtrafficpolicies"}, // a service's own limits, lower than the platform's
	{"gateway.networking.k8s.io", "HTTPRoute", "httproutes"},
	{"policy", "PodDisruptionBudget", "poddisruptionbudgets"},
}

// builder is a repository whose images may run, made by the platform's build.
type builder struct{ Name, Repository string }

// clusterTenancy writes the tenant's setup on a cluster: its namespace, closed by default, its quota, and which images it may run.
func (r *renderer) clusterTenancy(t target, q quota) error {
	s, production := r.service, t.Env == "production"
	laptop := ""
	if t.Provider == "kind" && r.laptop != "" {
		laptop = "            " + strings.ReplaceAll(r.laptop, "\n", "\n            ")
	}
	text, err := fill("cluster.yaml.tmpl", map[string]any{
		"Namespace": s.namespace,
		"Cluster":   t.Name,
		"Kinds":     deployKinds,
		"Quota":     q,
		"Platform":  r.platform.repository,
		"Builders":  []builder{{"tenant", s.source}, {"platform", r.platform.repository}},
		"Laptop":    laptop,
		// shortcut: unsigned images are only reported elsewhere, until a real cluster has run a signed one. Then refuse everywhere, and drop the label.
		"Refuse": production || t.Provider == "kind",
		// Copies on different machines. A KIND cluster has one machine for tenants.
		"Spread": production && t.Provider != "kind",
	})
	r.out[path.Join(t.dir(), "_cluster", "tenants", s.namespace, "_tenant.yaml")] = text // no service's name starts with _
	return err
}

// owners are people, by GitHub name, and teams as Dex sends them, <org>:<team>.
type owners struct{ People, Teams []string }

func (o owners) All() []string { return slices.Concat(o.People, o.Teams) }

// project is an Argo CD project and who owns it.
type project struct {
	Name, Repository string
	Owners           owners
}

// access is who may enter secrets, and where.
type access struct {
	Namespace, Suffix, Role, Path string
	Owners                        owners
}

type accessRole struct{ Object, Name, Claim, Who string }

func (a access) Roles() []accessRole {
	var roles []accessRole
	if len(a.Owners.People) > 0 {
		roles = append(roles, accessRole{"owners" + a.Suffix, a.Role, "preferred_username", strings.Join(a.Owners.People, ",")})
	}
	if len(a.Owners.Teams) > 0 {
		roles = append(roles, accessRole{"owner-teams" + a.Suffix, a.Role + ".team", "groups", strings.Join(a.Owners.Teams, ",")})
	}
	return roles
}

type hubData struct {
	Namespace, Hub, RepositoryID, Viewers, Git string
	Clusters                                   []string
	DeployKinds, Kinds                         []kind
	Access                                     access
	repository                                 string
}

// Project is for the template, which has two: one for workloads, and one for claims on the hub. A namespace has no dot, so the second
// can't be another tenant's.
func (d hubData) Project(name string) project { return project{name, d.repository, d.Access.Owners} }

// hubTenancy writes the tenant's setup on each hub: its namespace for claims, its Argo CD projects, and who may enter its secrets.
// A project lists every cluster of that hub that takes the tenant, so a service can move without a change here.
func (r *renderer) hubTenancy(targets []target) error {
	s := r.service
	code, err := readOwners(r.repoDir())
	if err != nil {
		return err
	}
	var hubs []string
	for _, t := range targets {
		hubs = append(hubs, t.Hub)
	}
	slices.Sort(hubs)
	for _, name := range slices.Compact(hubs) {
		hub, _ := r.platform.hub(name) // the inventory was checked
		var clusters []string
		for _, c := range r.hosts() {
			if c.Hub == name {
				clusters = append(clusters, c.Name)
			}
		}
		slices.Sort(clusters)
		dir := path.Join("clusters", "_hub", name, "tenants", s.namespace)
		text, err := fill("hub.yaml.tmpl", hubData{
			Namespace: s.namespace, Hub: name, RepositoryID: s.id, repository: s.repository,
			Viewers:     strings.Join(code.everyone().All(), ","),
			Git:         cmp.Or(r.GitOpsURL, hub.Git),
			Clusters:    clusters,
			DeployKinds: deployKinds, Kinds: r.platform.claimKinds,
			Access: access{s.namespace, "", s.namespace, s.namespace, code.of("*")},
		})
		if err != nil {
			return err
		}
		r.out[dir+"/_tenant.yaml"] = text

		// The owners of this service's folder: the same, for its own secrets only.
		own := code.of("/.stonekey/" + s.name + "/")
		if len(own.All()) == 0 {
			continue
		}
		text, err = fill("service-owners.yaml.tmpl", map[string]any{
			"Repository": s.repository, "Service": s.name,
			"Access": access{s.namespace, "--" + s.name, s.namespace + "--" + s.name, s.namespace + "/" + s.name, own},
		})
		if err != nil {
			return err
		}
		r.out[path.Join(dir, s.name, "_owners.yaml")] = text
	}
	return nil
}

// codeOwners is who owns each pattern in CODEOWNERS. Only the exact pattern counts, and never one that covers it, so access is only ever
// given on purpose.
type codeOwners map[string][]string

// readOwners reads the file that GitHub would use.
func readOwners(repo string) (codeOwners, error) {
	for _, in := range []string{".github", "", "docs"} {
		raw, err := os.ReadFile(filepath.Join(repo, in, "CODEOWNERS"))
		if os.IsNotExist(err) {
			continue
		}
		if err != nil {
			return nil, err
		}
		all := codeOwners{}
		for line := range strings.Lines(string(raw)) {
			line, _, _ = strings.Cut(line, "#")
			if f := strings.Fields(line); len(f) > 0 {
				all[f[0]] = f[1:] // the last line wins, as on GitHub
			}
		}
		return all, nil
	}
	return nil, nil
}

var (
	person = regexp.MustCompile(`^@([A-Za-z0-9_-]+)$`)
	team   = regexp.MustCompile(`^@([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)$`)
)

func (c codeOwners) of(pattern string) owners { return newOwners(c[pattern]) }

func (c codeOwners) everyone() owners {
	var all []string
	for _, who := range c {
		all = append(all, who...)
	}
	return newOwners(all)
}

// newOwners sorts people from teams. Email addresses don't count.
func newOwners(names []string) owners {
	var o owners
	for _, n := range names {
		if m := person.FindStringSubmatch(n); m != nil {
			o.People = append(o.People, m[1])
		} else if m := team.FindStringSubmatch(n); m != nil {
			o.Teams = append(o.Teams, m[1]+":"+m[2])
		}
	}
	slices.Sort(o.People)
	slices.Sort(o.Teams)
	return owners{slices.Compact(o.People), slices.Compact(o.Teams)}
}

// cloudRole writes the AWS role a service with a bucket runs as, on the hub. Each of its buckets adds its own permission to the role
// (claims/bucket/composition.yaml). It isn't part of a claim, because a service has one role for all its buckets.
func (r *renderer) cloudRole(t target, claims []claimFile) error {
	if t.Storage != "s3" || len(claimed(claims, "Bucket")) == 0 {
		return nil
	}
	s := r.service
	of := t.Name + "/" + s.namespace + "/" + s.name
	hash := sha1.Sum(fmt.Appendf(nil, "blob %d\x00%s", len(of), of)) //nolint:gosec // as above
	id := s.namespace + "-" + s.name
	text, err := fill("cloud-role.yaml.tmpl", map[string]any{
		"Repository": s.repository, "Service": s.name, "Namespace": s.namespace, "Cluster": t.Cluster,
		"Region": r.platform.regions[t.Region].Providers[t.Provider],
		// At most 64 characters, and different for every cluster, as the whole account shares them.
		"ID": fmt.Sprintf("%s-%x", id[:min(55, len(id))], hash[:4]),
	})
	r.out[path.Join("clusters", "_hub", t.Hub, "tenants", s.namespace, s.name, t.Env, t.Name+".yaml")] = text
	return err
}
