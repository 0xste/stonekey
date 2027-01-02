package render

import (
	"errors"
	"fmt"
	"maps"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"go.yaml.in/yaml/v3"
)

// platform is what the platform offers: its clusters, regions, quotas and claims.
type platform struct {
	repository string // whose builds we trust
	clusters   []Cluster
	regions    map[string]Region
	fallback   string // the region for clients of no other
	envs       []environment
	quotas     quotas
	claimKinds []kind
	claimAPIs  []string          // "<apiVersion> <kind>" that a tenant may submit
	defaults   map[string]object // the settings of a kind of claim when the team doesn't say
	forms      map[string]form
}

// Cluster is a row of the inventory.
type Cluster struct {
	Name       string   `yaml:"cluster"`
	Provider   string   `yaml:"provider"`
	Role       string   `yaml:"role"`
	Git        string   `yaml:"git"`
	Env        string   `yaml:"env"`
	Region     string   `yaml:"region"`
	Target     string   `yaml:"target"`
	Hub        string   `yaml:"hub"`
	Kubernetes string   `yaml:"kubernetes"` // its own version, on a local cluster that the hub makes
	Without    []string `yaml:"without"`    // add-ons it doesn't get
	Storage    string   `yaml:"storage"`
	DNSTarget  string   `yaml:"dnsTarget"`
	Tenants    []string `yaml:"tenants"`
	Project    *struct {
		ID     string `yaml:"id"`
		Number string `yaml:"number"`
	} `yaml:"project"`
}

// hosts says whether the cluster takes this repository. Without a list it takes every one.
func (c Cluster) hosts(repository string) bool {
	return c.Tenants == nil || slices.Contains(c.Tenants, repository)
}

type Region struct {
	Continents []string          `yaml:"continents"`
	Failover   []string          `yaml:"failover"`
	Providers  map[string]string `yaml:"providers"` // the provider's own name for it
}

type environment struct {
	name    string
	Regions []string          `yaml:"regions"`
	Domain  map[string]string `yaml:"domain"`
}

// form is what we read of a kind of claim's form (docs/platform/claims.md).
type form struct {
	Platforms       object
	NotInProduction string `yaml:"notInProduction"` // why
}

// refuses says why a cluster doesn't take a kind of claim. One that production takes is offered everywhere.
func (p *platform) refuses(kind string, c Cluster) string {
	f := p.forms[kind]
	if f.NotInProduction == "" {
		return ""
	}
	if _, offered := f.Platforms[c.Provider]; !offered {
		return fmt.Sprintf("%s isn't offered on %s, where the service runs too. Only on: %s", kind, c.Provider, strings.Join(slices.Sorted(maps.Keys(f.Platforms)), ", "))
	}
	if c.Env == "production" {
		return fmt.Sprintf("production refuses %s: %s Put the claim in the folders of the environments that may have it, such as acceptance/claims/", kind, f.NotInProduction)
	}
	return ""
}

type quotas struct {
	Environments map[string]map[string]string            `yaml:"environments"`
	Tenants      map[string]map[string]map[string]string `yaml:"tenants"`
}

// kind is a Kubernetes kind that a tenant's deploy may contain.
type kind struct{ Group, Kind, Plural string }

// PlatformRepository is the <owner>/<name> of the platform's own repository, whose builds we trust.
func PlatformRepository(root string) (string, error) {
	var about struct{ Repository string }
	if err := ReadYAML(filepath.Join(root, "platform", "inventory", "platform.yaml"), &about); err != nil {
		return "", err
	}
	if !regexp.MustCompile(`^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$`).MatchString(about.Repository) {
		return "", fmt.Errorf("platform/inventory/platform.yaml: repository '%s' must be <owner>/<name>", about.Repository)
	}
	return about.Repository, nil
}

// BuildIssuer and BuildWorkflow are who signs an image we trust: the platform repository's own build workflow, on main.
const BuildIssuer = "https://token.actions.githubusercontent.com"

// BuildWorkflow is that workflow's name in a signature.
func BuildWorkflow(platform string) string {
	return "https://github.com/" + platform + "/.github/workflows/build.yml@refs/heads/main"
}

func loadPlatform(o Options) (*platform, error) {
	p := &platform{}
	var err error
	if p.repository, err = PlatformRepository(o.Root); err != nil {
		return nil, err
	}
	if err := p.loadClaims(o.Root); err != nil {
		return nil, err
	}
	if err := p.loadRegions(o.Regions); err != nil {
		return nil, err
	}
	if err := ReadYAML(o.Quotas, &p.quotas); err != nil {
		return nil, err
	}
	var inventory struct{ Clusters []Cluster }
	if err := ReadYAML(o.Inventory, &inventory); err != nil {
		return nil, err
	}
	p.clusters = inventory.Clusters
	return p, p.check()
}

// loadClaims reads the platform's own claim APIs. A tenant may submit nothing else: it would run on the hub, next to the platform's credentials.
func (p *platform) loadClaims(root string) error {
	files, err := filepath.Glob(filepath.Join(root, "claims", "*", "definition.yaml"))
	if err != nil {
		return err
	}
	p.defaults, p.forms = map[string]object{}, map[string]form{}
	for _, f := range files {
		var d struct {
			Spec struct {
				Group    string
				Names    struct{ Kind, Plural string }
				Versions []struct {
					Name   string
					Served bool
					Schema struct {
						OpenAPIV3Schema struct {
							Properties struct{ Spec object }
						} `yaml:"openAPIV3Schema"`
					}
				}
			}
		}
		if err := ReadYAML(f, &d); err != nil {
			return err
		}
		k := kind{d.Spec.Group, d.Spec.Names.Kind, d.Spec.Names.Plural}
		if !slices.Contains(p.claimKinds, k) {
			p.claimKinds = append(p.claimKinds, k)
		}
		for _, v := range d.Spec.Versions {
			if v.Served {
				p.claimAPIs = append(p.claimAPIs, k.Group+"/"+v.Name+" "+k.Kind)
				p.defaults[k.Kind] = defaults(v.Schema.OpenAPIV3Schema.Properties.Spec)
			}
		}
		if file := filepath.Join(filepath.Dir(f), "form.yaml"); exists(file) {
			var said form
			if err := ReadYAML(file, &said); err != nil {
				return err
			}
			p.forms[k.Kind] = said
		}
	}
	slices.SortFunc(p.claimKinds, func(a, b kind) int { return strings.Compare(a.Group+a.Kind, b.Group+b.Kind) })
	if len(p.claimAPIs) == 0 {
		return errors.New("no claim APIs in claims/")
	}
	return nil
}

// defaults reads from a schema what Kubernetes would fill in.
func defaults(schema object) object {
	out := object{}
	properties := child(schema, "properties")
	for name := range properties {
		property := child(properties, name)
		if v, ok := property["default"]; ok {
			out[name] = v
		} else if inside := defaults(property); len(inside) > 0 {
			out[name] = inside
		}
	}
	return out
}

func (p *platform) loadRegions(file string) error {
	var r struct {
		Regions      map[string]Region
		Default      string
		Environments yaml.Node // in their own order, which is the order of delivery
	}
	if err := ReadYAML(file, &r); err != nil {
		return err
	}
	p.regions, p.fallback = r.Regions, r.Default
	for i := 0; i+1 < len(r.Environments.Content); i += 2 {
		e := environment{name: r.Environments.Content[i].Value}
		if err := r.Environments.Content[i+1].Decode(&e); err != nil {
			return fmt.Errorf("%s: %s: %w", file, e.name, err)
		}
		for _, name := range e.Regions {
			if _, ok := p.regions[name]; !ok {
				return fmt.Errorf("registry: environment %s lists unknown region '%s'", e.name, name)
			}
		}
		p.envs = append(p.envs, e)
	}
	return nil
}

// workloads are the clusters that run services. The others are hubs.
func (p *platform) workloads() []Cluster {
	return slices.DeleteFunc(slices.Clone(p.clusters), func(c Cluster) bool { return c.Role != "" && c.Role != "workload" })
}

// providers of the clusters that run services, sorted.
func (p *platform) providers() []string {
	var names []string
	for _, c := range p.workloads() {
		names = append(names, c.Provider)
	}
	slices.Sort(names)
	return slices.Compact(names)
}

func (p *platform) envNames() []string {
	var names []string
	for _, e := range p.envs {
		names = append(names, e.name)
	}
	return names
}

// hub returns the hub with this name.
func (p *platform) hub(name string) (Cluster, bool) {
	i := slices.IndexFunc(p.clusters, func(c Cluster) bool { return c.Name == name && c.Role == "mgmt" && c.Git != "" })
	if i < 0 {
		return Cluster{}, false
	}
	return p.clusters[i], true
}

// hubOf returns the name of a cluster's hub, or nothing for a cluster that isn't in the inventory.
func (p *platform) hubOf(name string) string {
	for _, c := range p.workloads() {
		if c.Name == name {
			return c.Hub
		}
	}
	return ""
}

func (p *platform) check() error {
	hubs, projects := map[string]string{}, map[string]string{}
	for _, c := range p.workloads() {
		if !slices.Contains([]string{"s3", "gcs", "s3-compatible"}, c.Storage) {
			return fmt.Errorf("inventory: cluster %s needs storage: s3, gcs or s3-compatible", c.Name)
		}
		r, ok := p.regions[c.Region]
		if !ok {
			return fmt.Errorf("inventory: cluster %s is in unknown region '%s'", c.Name, c.Region)
		}
		if r.Providers[c.Provider] == "" {
			return fmt.Errorf("inventory: region '%s' has no mapping for provider '%s' (cluster %s); add regions.%[1]s.providers.%[2]s", c.Region, c.Provider, c.Name)
		}
		if _, ok := p.hub(c.Hub); !ok {
			return fmt.Errorf("inventory: cluster %s needs hub: a cluster with role: mgmt and git", c.Name)
		}
		// A region's buckets belong to no cluster, so two hubs would manage the same one.
		group := c.Provider + "/" + c.Env
		if other, ok := hubs[group]; ok && other != c.Hub {
			return fmt.Errorf("inventory: the clusters of %s need the same hub", group)
		}
		hubs[group] = c.Hub
		if c.Storage == "gcs" && (c.Project == nil || c.Project.ID == "" || c.Project.Number == "") {
			return fmt.Errorf("inventory: cluster %s needs project: { id, number }, for access to Google storage", c.Name)
		}
		// A ServiceAccount is the same Google identity on every cluster of a project, so a service in one environment
		// could use its bucket in the other.
		if c.Project != nil {
			if env, ok := projects[c.Project.ID]; ok && env != c.Env {
				return fmt.Errorf("inventory: project %s is used by more than one environment", c.Project.ID)
			}
			projects[c.Project.ID] = c.Env
		}
	}
	return nil
}
