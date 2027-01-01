// Package publish puts the platform's own layer in the GitOps repository: what Argo CD installs on the hub and on every workload cluster.
package publish

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io/fs"
	"maps"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strings"

	"go.yaml.in/yaml/v3"

	"stonekey.xyz/cli/internal/render"
)

// Options says what to publish. The command documents each.
type Options struct {
	render.Options
	Hub                                 string
	Off                                 []string // services the hub doesn't run, <org>/<repo>/<service>
	Start, Stop                         string   // a local cluster for the hub to make, or to delete
	Telemetry, Agents, Tetragon, GitHub bool
	ClientID, Admins                    string // of real GitHub sign-in
	ArgoCDValues, CrossplaneValues      []string
}

// publisher builds the whole layer in memory first, so that a mistake in the inventory or a manifest fails before the repository is touched.
// Argo CD prunes: half a platform/hub would delete what is on the hub.
type publisher struct {
	Options
	hub      render.Cluster
	clusters []render.Cluster // of that hub
	regions  map[string]render.Region
	stage    map[string]string // files, by their path in platform/
}

// Run publishes what a hub and its clusters get.
func Run(ctx context.Context, o Options) error {
	p := &publisher{Options: o, stage: map[string]string{}}
	all, err := p.inventory()
	if err != nil {
		return err
	}
	i := slices.IndexFunc(all, func(c render.Cluster) bool {
		return c.Role == "mgmt" && (c.Name == o.Hub || o.Hub == "" && c.Provider == "kind")
	})
	if i >= 0 {
		p.hub = all[i]
		p.Hub = p.hub.Name
	}
	// The files still have the local test tokens, people and storage in them (docs/platform/gitops-bridge.md).
	if !o.NoCommit && p.hub.Provider != "kind" {
		return fmt.Errorf("%s is not a local hub: its files are only safe on a laptop, so they can be looked at (NO_COMMIT=1) but not published", p.Hub)
	}
	for _, c := range workloads(all) {
		if c.Hub == p.Hub && i >= 0 {
			p.clusters = append(p.clusters, c)
		}
	}
	if len(p.clusters) == 0 {
		return fmt.Errorf("%s: no cluster has hub: %s", o.Inventory, p.Hub)
	}
	if p.hub.Git == "" {
		return fmt.Errorf("%s: hub '%s' needs git", o.Inventory, p.hub.Name)
	}
	for _, step := range []func() error{p.manifests, p.claims, p.localClusters, p.trustLaptop, p.telemetry, p.sources, p.signIn, p.check, p.environments, p.values} {
		if err := step(); err != nil {
			return err
		}
	}
	return p.save(ctx)
}

// Environments writes only what compositions know about each workload cluster, of any hub, into a folder.
func Environments(o Options, dir string) error {
	p := &publisher{Options: o}
	all, err := p.inventory()
	if err != nil {
		return err
	}
	for _, c := range workloads(all) {
		text, err := environment(o.Options, c, p.regions)
		if err != nil {
			return err
		}
		if err := write(filepath.Join(dir, c.Name+".yaml"), text); err != nil {
			return err
		}
	}
	return nil
}

func (p *publisher) inventory() ([]render.Cluster, error) {
	var regions struct{ Regions map[string]render.Region }
	var inventory struct{ Clusters []render.Cluster }
	err := errors.Join(render.ReadYAML(p.Regions, &regions), render.ReadYAML(p.Inventory, &inventory))
	p.regions = regions.Regions
	return inventory.Clusters, err
}

func workloads(all []render.Cluster) []render.Cluster {
	return slices.DeleteFunc(slices.Clone(all), func(c render.Cluster) bool { return c.Role != "" && c.Role != "workload" })
}

// copy takes the manifests in a folder of the checkout, unless skip says no to a path in it. Only *.yaml: Argo CD applies all there is, so never
// tests or scripts. It would also read .yml and .json, so those are refused rather than dropped silently.
func (p *publisher) copy(from, to string, skip func(in string) bool) error {
	root := filepath.Join(p.Root, from)
	return filepath.WalkDir(root, func(file string, e fs.DirEntry, err error) error {
		if err != nil || e.IsDir() {
			return err
		}
		in, err := filepath.Rel(root, file)
		if err != nil || skip != nil && skip(filepath.ToSlash(in)) {
			return err
		}
		switch filepath.Ext(file) {
		case ".yml", ".json":
			return fmt.Errorf("%s: use .yaml (publish copies only *.yaml)", path.Join(from, filepath.ToSlash(in)))
		case ".yaml":
			text, err := os.ReadFile(file)
			p.stage[path.Join(to, filepath.ToSlash(in))] = string(text)
			return err
		}
		return nil
	})
}

func under(dirs ...string) func(string) bool {
	return func(in string) bool {
		return slices.ContainsFunc(dirs, func(d string) bool { return strings.HasPrefix(in, d+"/") })
	}
}

// containing lists the files under a path with this text in them.
func (p *publisher) containing(dir, text string) []string {
	return slices.DeleteFunc(slices.Sorted(maps.Keys(p.stage)), func(f string) bool {
		return !strings.HasPrefix(f, dir) || !strings.Contains(p.stage[f], text)
	})
}

func (p *publisher) replace(old, new string) {
	for f, text := range p.stage {
		p.stage[f] = strings.ReplaceAll(text, old, new)
	}
}

// check refuses what isn't a cluster object: placeholders nobody filled in, settings, or a package's metadata, which is no cluster API.
func (p *publisher) check() error {
	for _, file := range slices.Sorted(maps.Keys(p.stage)) {
		docs, err := p.docs(file)
		if err != nil {
			return err
		}
		settings, apps := "", 0
		for i, d := range docs {
			kind, api := value(d, "kind"), value(d, "apiVersion")
			if kind == "" || api == "" {
				return fmt.Errorf("platform/%s: document %d has no apiVersion/kind", file, i)
			}
			if strings.HasPrefix(api, "meta.pkg.crossplane.io/") {
				return fmt.Errorf("platform/%s: package metadata (%s) is not a cluster object", file, kind)
			}
			// Grafana's dashboards have their own, in the same form.
			if found := unfilled(d); found != "" && value(d, "metadata", "name") != "grafana-dashboards" {
				return fmt.Errorf("platform/%s: unsubstituted placeholder: %s", file, found)
			}
			switch kind {
			case "ConfigMap":
				if data := get(d, "data"); data != nil {
					text, err := yaml.Marshal(data)
					if err != nil {
						return err
					}
					settings += string(text)
				}
			case "Deployment", "DaemonSet":
				apps++
			}
		}
		if settings == "" || apps == 0 {
			continue
		}
		// Most apps read their settings only when they start. A fingerprint of those in the same file restarts them when they change, and only then.
		mark := fmt.Sprintf("%x", sha256.Sum256([]byte(settings)))[:12]
		err = p.edit(file, "", []string{"Deployment", "DaemonSet"}, func(d *yaml.Node) error {
			return set(d, mark, "spec", "template", "metadata", "annotations", "stonekey.xyz/settings")
		})
		if err != nil {
			return err
		}
	}
	return nil
}

// edit changes the documents of one file that are of a kind and, unless it is empty, have a name. There has to be one.
func (p *publisher) edit(file, name string, kinds []string, change func(*yaml.Node) error) error {
	docs, err := p.docs(file)
	if err != nil {
		return err
	}
	found := false
	for _, d := range docs {
		if slices.Contains(kinds, value(d, "kind")) && (name == "" || value(d, "metadata", "name") == name) {
			found = true
			if err := change(d); err != nil {
				return fmt.Errorf("platform/%s: %w", file, err)
			}
		}
	}
	if !found {
		return fmt.Errorf("platform/%s: no %s %s to change", file, strings.Join(kinds, " or "), name)
	}
	p.stage[file], err = encode(docs)
	return err
}

func (p *publisher) docs(file string) ([]*yaml.Node, error) {
	docs, err := parse(p.stage[file])
	if err != nil {
		return nil, fmt.Errorf("platform/%s: not valid YAML: %w", file, err)
	}
	return docs, nil
}

func (p *publisher) save(ctx context.Context) error {
	if !p.NoCommit {
		if err := render.InitGitOps(ctx, p.Options.Options); err != nil {
			return err
		}
	}
	dir := filepath.Join(p.GitOpsDir, "platform")
	if err := os.RemoveAll(dir); err != nil {
		return err
	}
	for file, text := range p.stage {
		if err := write(filepath.Join(dir, file), text); err != nil {
			return err
		}
	}
	if p.NoCommit {
		return nil
	}
	return render.CommitGitOps(ctx, p.Options.Options, "publish platform")
}
