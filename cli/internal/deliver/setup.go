package deliver

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"go.yaml.in/yaml/v3"

	"stonekey.xyz/cli/internal/render"
)

var (
	setupFile   = regexp.MustCompile(`^clusters/(_hub/|([^/]+/){4}_cluster/)`)
	viewers     = regexp.MustCompile(`(?m)^    stonekey\.xyz/viewers: "([^"]*)"`)
	groups      = regexp.MustCompile(`(?m)^      groups: \[(.*)\]$`)
	boundClaims = regexp.MustCompile(`(?m)^    boundClaims: \{ [a-z_]+: "([^"]*)" \}$`)
)

// sameSetup checks a tenant's setup. Argo CD applies that with its own full rights (platform/bootstrap/root-apps.yaml), so its content is
// never taken on trust. It is made here again from the little a tenant decides in it, read back from the files: who the owners are, and
// where each service may connect. Anything that doesn't come out exactly the same is refused.
// shortcut: assumes every cluster takes this tenant. Give it the real placement when the inventory has a tenants list.
func (d *Delivery) sameSetup(ctx context.Context, changes []change) error {
	s := &setup{Delivery: d, files: map[string]string{}}
	for _, c := range changes {
		if c.deleted || !setupFile.MatchString(c.path) {
			continue
		}
		text, err := d.git(ctx, "show", ":"+c.path)
		if err != nil {
			return err
		}
		s.files[c.path] = text
		s.paths = append(s.paths, c.path)
	}
	if len(s.paths) == 0 {
		return nil
	}
	var err error
	// Next to the repository, because the renderer looks there for this machine's signing key.
	if s.tmp, err = os.MkdirTemp(filepath.Dir(d.GitOpsDir), "setup."); err != nil {
		return err
	}
	defer os.RemoveAll(s.tmp)
	// Our own empty chart: the workload isn't compared, and any Helm can render it.
	for name, text := range map[string]string{"values.yaml": "{}\n", "Chart.yaml": "apiVersion: v2\nname: none\nversion: 0.0.0\n"} {
		if err := write(filepath.Join(s.tmp, "chart", name), text); err != nil {
			return err
		}
	}
	services := []string{""} // none, for what all of its services share
	for _, p := range s.paths {
		if name := s.serviceOf(p); !slices.Contains(services, name) {
			services = append(services, name)
		}
	}
	for _, name := range services {
		if err := s.same(ctx, name); err != nil {
			return err
		}
	}
	return nil
}

// setup is a tenant's setup that is made again.
type setup struct {
	*Delivery
	tmp   string
	paths []string
	files map[string]string
}

// serviceOf is the service a setup file is for, or nothing for what all of a tenant's services share. The path was checked before.
func (s *setup) serviceOf(p string) string {
	part := strings.Split(p, "/")
	name := part[5] // clusters/_hub/<hub>/tenants/<ns>/<service>/…
	if part[1] != "_hub" {
		name = strings.TrimSuffix(part[8], ".yaml") // clusters/<provider>/<env>/<region>/<cluster>/_cluster/tenants/<ns>/<service>.yaml
	}
	if strings.HasPrefix(name, "_") {
		return ""
	}
	return name
}

// same makes the setup of one service again, and compares it.
func (s *setup) same(ctx context.Context, name string) error {
	work, err := os.MkdirTemp(s.tmp, "made.")
	if err != nil {
		return err
	}
	folder := name
	if name == "" {
		folder = "setup"
	}
	o := s.Options
	o.ServiceDir, o.GitOpsDir = filepath.Join(work, "repo", ".stonekey", folder), filepath.Join(work, "out")
	o.ChartDir, o.Monorepo, o.Providers = filepath.Join(s.tmp, "chart"), true, s.providers()
	// It runs everywhere. Which of those clusters count is up to the providers above.
	if err := write(filepath.Join(o.ServiceDir, "values.yaml"), "placement: { providers: ['*'] }\n"); err != nil {
		return err
	}
	for _, c := range s.clusters {
		if c.Env != "" {
			if err := write(filepath.Join(o.ServiceDir, c.Env, "values.yaml"), ""); err != nil {
				return err
			}
		}
	}
	owners := ""
	for _, p := range s.paths {
		text, part := s.files[p], strings.Split(p, "/")
		switch {
		case part[1] == "_hub" && part[5] == "_tenant.yaml":
			owners += "/viewers " + names(viewers.FindStringSubmatch(text)) + "\n* " + names(groups.FindStringSubmatch(text)) + "\n"
		case name == "" || s.serviceOf(p) != name:
		case part[1] == "_hub" && part[6] == "_owners.yaml":
			var all []string
			for _, m := range boundClaims.FindAllStringSubmatch(text, -1) {
				all = append(all, m[1])
			}
			owners += "/.stonekey/" + name + "/ " + names([]string{"", strings.Join(all, ",")}) + "\n"
		case part[1] == "_hub": // …/<service>/<env>/<cluster>.yaml, the cloud role of a service with a bucket
			c := s.cluster(strings.TrimSuffix(part[7], ".yaml"))
			if err := withBucket(filepath.Join(o.ServiceDir, part[6], c.Region)); err != nil {
				return err
			}
		default: // the network rules
			dir := filepath.Join(o.ServiceDir, part[2], part[3])
			values, databases, stores, err := readNetwork(text)
			if err != nil {
				return s.refuse("can't read %s: %w", p, err)
			}
			if err := write(filepath.Join(dir, "values.yaml"), values); err != nil {
				return err
			}
			if stores {
				if err := withBucket(dir); err != nil {
					return err
				}
			}
			for i, database := range databases {
				if err := withDatabase(dir, i, database); err != nil {
					return err
				}
			}
		}
	}
	if err := write(filepath.Join(work, "repo", "CODEOWNERS"), owners); err != nil {
		return err
	}
	var log bytes.Buffer
	o.Stdout, o.Stderr = &log, &log
	if err := render.Run(ctx, o); err != nil {
		fmt.Fprint(s.Stderr, log.String())
		return s.refuse("its setup can't be made again from what it says: %w", err)
	}
	for _, p := range s.paths {
		if s.serviceOf(p) != name {
			continue
		}
		made, err := os.ReadFile(filepath.Join(o.GitOpsDir, p))
		if err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
		if err != nil || string(made) != s.files[p] {
			diff := exec.CommandContext(ctx, "diff", "-N", filepath.Join(o.GitOpsDir, p), "-")
			diff.Stdin, diff.Stdout, diff.Stderr = strings.NewReader(s.files[p]), s.Stderr, s.Stderr
			_ = diff.Run() // only to show it
			return s.refuse("%s is not what the platform makes", p)
		}
	}
	return nil
}

// providers are those of the files, and one for each hub: no others need rendering.
func (s *setup) providers() []string {
	var all []string
	for _, p := range s.paths {
		part := strings.Split(p, "/")
		if part[1] != "_hub" {
			all = append(all, part[1])
			continue
		}
		if i := slices.IndexFunc(s.clusters, func(c cluster) bool { return c.Hub == part[2] }); i >= 0 {
			all = append(all, s.clusters[i].Provider)
		}
		if len(part) == 8 {
			all = append(all, s.cluster(strings.TrimSuffix(part[7], ".yaml")).Provider)
		}
	}
	slices.Sort(all)
	return slices.DeleteFunc(slices.Compact(all), func(p string) bool { return p == "" })
}

// cluster is the row with this name, or an empty one. Nothing is rendered for that, so its file is refused.
func (d *Delivery) cluster(name string) cluster {
	if i := slices.IndexFunc(d.clusters, func(c cluster) bool { return c.Name == name }); i >= 0 {
		return d.clusters[i]
	}
	return cluster{}
}

// names are people and teams from a match, as in CODEOWNERS.
func names(match []string) string {
	if match == nil {
		return ""
	}
	var all []string
	for n := range strings.SplitSeq(strings.NewReplacer(`"`, "", " ", "", ":", "/").Replace(match[1]), ",") {
		if n != "" {
			all = append(all, "@"+n)
		}
	}
	return strings.Join(all, " ")
}

const namespaceName = "kubernetes.io/metadata.name"

type peer struct {
	NamespaceSelector struct {
		MatchLabels map[string]string `yaml:"matchLabels"`
	} `yaml:"namespaceSelector"`
	IPBlock *struct{ CIDR string } `yaml:"ipBlock"`
}

// policy is what we write of a NetworkPolicy or a CiliumNetworkPolicy.
type policy struct {
	Spec struct {
		Ingress []struct{ From []peer }
		Egress  []struct {
			To          []peer
			ToEndpoints []struct {
				MatchLabels map[string]string `yaml:"matchLabels"`
			} `yaml:"toEndpoints"`
			Ports      []struct{ Port int }
			ToServices []any `yaml:"toServices"`
			ToFQDNs    []struct {
				Name    string `yaml:"matchName"`
				Pattern string `yaml:"matchPattern"`
			} `yaml:"toFQDNs"`
		}
	}
}

// readNetwork reads a service's network values back from its rules, which databases it may reach, and whether it may reach the storage of buckets.
func readNetwork(text string) (values string, databases []string, stores bool, err error) {
	type addressRange struct {
		CIDR string `yaml:"cidr"`
		Port int    `yaml:"port"`
	}
	var from, to, hosts []string
	var ranges []addressRange
	tenant := func(p peer) string {
		return strings.Replace(p.NamespaceSelector.MatchLabels[namespaceName], "--", "/", 1)
	}
	d := yaml.NewDecoder(strings.NewReader(text))
	for {
		var p policy
		if err := d.Decode(&p); errors.Is(err, io.EOF) {
			break
		} else if err != nil {
			return "", nil, false, err
		}
		for _, in := range p.Spec.Ingress {
			for _, f := range in.From {
				from = append(from, tenant(f))
			}
		}
		for _, out := range p.Spec.Egress {
			for _, t := range out.To {
				if t.IPBlock == nil {
					to = append(to, tenant(t))
				} else if len(out.Ports) > 0 {
					ranges = append(ranges, addressRange{t.IPBlock.CIDR, out.Ports[0].Port})
				}
			}
			for _, e := range out.ToEndpoints {
				if name, ok := e.MatchLabels["cnpg.io/cluster"]; ok { // whose it is isn't read: it is made again as this tenant's
					databases = append(databases, name)
				}
			}
			pattern := false
			for _, n := range out.ToFQDNs {
				pattern = pattern || n.Pattern != ""
			}
			stores = stores || pattern || len(out.ToServices) > 0
			for _, n := range out.ToFQDNs {
				if !pattern {
					hosts = append(hosts, n.Name)
				}
			}
		}
	}
	out, err := yaml.Marshal(map[string]any{"network": map[string]any{
		"allowFrom": from, "allowTo": map[string]any{"tenants": to, "ranges": ranges, "hosts": hosts}}})
	return string(out), databases, stores, err
}

// withBucket gives the service a bucket in a region of an environment. What is in it isn't compared.
func withBucket(dir string) error {
	return write(filepath.Join(dir, "claims", "any.yaml"), "apiVersion: platform.stonekey.xyz/v1alpha1\nkind: Bucket\nmetadata: { name: any }\n")
}

// withDatabase gives the service a database in a region of an environment. Only its name is compared, and the order.
func withDatabase(dir string, i int, name string) error {
	out, err := yaml.Marshal(map[string]any{"apiVersion": "platform.stonekey.xyz/v1alpha1", "kind": "Postgres", "metadata": map[string]any{"name": name},
		"spec": map[string]any{"majorVersion": "18", "resources": map[string]any{"cpu": "50m", "memory": "256Mi", "diskSize": "1Gi"}}})
	if err != nil {
		return err
	}
	return write(filepath.Join(dir, "claims", fmt.Sprintf("database-%03d.yaml", i)), string(out))
}

func write(file, text string) error {
	if err := os.MkdirAll(filepath.Dir(file), 0o755); err != nil {
		return err
	}
	return os.WriteFile(file, []byte(text), 0o644)
}
