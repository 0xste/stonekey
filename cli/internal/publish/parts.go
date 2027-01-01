package publish

// What is published, part by part. Each puts its files in the stage.

import (
	"errors"
	"fmt"
	"maps"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"go.yaml.in/yaml/v3"

	"stonekey.xyz/cli/internal/render"
)

var without = regexp.MustCompile(`stonekey\.xyz/without-([a-z-]+)`)

func (p *publisher) manifests() error {
	err := errors.Join(
		p.copy("platform/bootstrap", "hub", nil),
		p.copy("platform/hub", "hub", under("crossplane/tests", "crossplane/core")),
		// Part of Crossplane's own Application. One object can't have two.
		p.copy("platform/hub/crossplane/core", "crossplane", nil),
		p.copy("platform/workload", "workload", nil),
		p.copy("platform/cluster-api", "cluster-api", nil),
		p.copy("platform/clusters", "clusters", nil),
	)
	if err != nil {
		return err
	}
	// What only some clusters need, such as a cloud's provider, says so, by a provider or a storage.
	for _, file := range p.containing("hub/", "stonekey.xyz/only-for:") {
		docs, err := p.docs(file)
		if err != nil {
			return err
		}
		docs = slices.DeleteFunc(docs, func(d *yaml.Node) bool {
			only := value(d, "metadata", "annotations", "stonekey.xyz/only-for")
			return only != "" && !slices.ContainsFunc(p.clusters, func(c render.Cluster) bool { return only == c.Provider || only == c.Storage })
		})
		if p.stage[file], err = encode(docs); err != nil {
			return err
		}
	}
	// An add-on can be left out if its ApplicationSet asks for the label. The others protect tenants, so every cluster has them.
	optional := map[string]bool{}
	for _, file := range p.containing("hub/addons/", "stonekey.xyz/without-") {
		for _, m := range without.FindAllStringSubmatch(p.stage[file], -1) {
			optional[m[1]] = true
		}
	}
	for _, c := range p.clusters {
		for _, a := range c.Without {
			if !optional[a] {
				return fmt.Errorf("%s: can't leave out '%s', only: %s", p.Inventory, a, strings.Join(slices.Sorted(maps.Keys(optional)), " "))
			}
		}
	}
	return nil
}

// claims adds what a service can claim. What a claim makes for itself has a folder of its own in there (claims/bucket/stored-bucket/).
func (p *publisher) claims() error {
	kinds, err := folders(filepath.Join(p.Root, "claims"))
	if err != nil {
		return err
	}
	taken := map[string]bool{}
	for _, kind := range kinds {
		from := path.Join("claims", kind)
		steps, err := filepath.Glob(filepath.Join(p.Root, from, "composition*.yaml"))
		if err != nil {
			return err
		}
		if _, err := os.Stat(filepath.Join(p.Root, from, "definition.yaml")); err != nil || len(steps) == 0 {
			return fmt.Errorf("%s needs definition.yaml and a composition", from)
		}
		parts, err := folders(filepath.Join(p.Root, from))
		if err != nil {
			return err
		}
		own := func(in string) bool { return in == "form.yaml" || strings.Contains(in, "/") }
		for _, part := range append([]string{"."}, parts...) {
			name, skip := part, func(string) bool { return false }
			if part == "." {
				name, skip = kind, own
			}
			if part == "examples" {
				continue
			}
			if taken[name] {
				return fmt.Errorf("xrds/%s comes from more than one place", name)
			}
			taken[name] = true
			if err := p.copy(path.Join(from, part), path.Join("hub/crossplane/xrds", name), skip); err != nil {
				return err
			}
		}
	}
	// Local stand-ins for sign-in and secrets.
	return p.copy("local/emulators", "hub/emulators", func(in string) bool { return !strings.Contains(in, "/") })
}

func folders(dir string) ([]string, error) {
	entries, err := os.ReadDir(dir)
	var names []string
	for _, e := range entries {
		if e.IsDir() {
			names = append(names, e.Name())
		}
	}
	return names, err
}

// localClusters adds the clusters that the hub makes on this machine. Only when asked for, as a laptop can't hold them all. Then they stay.
func (p *publisher) localClusters() error {
	any := false
	for _, c := range p.clusters {
		if c.Provider != "kind" || c.Kubernetes == "" {
			continue
		}
		any = true
		file := path.Join("clusters", c.Name+".yaml")
		if _, err := os.Stat(filepath.Join(p.GitOpsDir, "platform", file)); c.Name == p.Stop || c.Name != p.Start && err != nil {
			continue
		}
		text, err := localCluster(p.Root, c)
		if err != nil {
			return err
		}
		p.stage[file] = text
	}
	if !any {
		return nil
	}
	docker, err := os.ReadFile(filepath.Join(p.Root, "local", "machines", "docker.yaml"))
	if err != nil {
		return err
	}
	p.stage["cluster-api/docker.yaml"] = string(docker)
	p.stage["clusters/class.yaml"], err = class(p.Root)
	return err
}

var hours = regexp.MustCompile(`^[1-9][0-9]*h$`)

func (p *publisher) telemetry() error {
	if !p.Telemetry { // for a run that doesn't need it: the hub then removes it everywhere
		maps.DeleteFunc(p.stage, func(f, _ string) bool { return strings.HasPrefix(f, "hub/addons/telemetry") })
	} else {
		if err := p.copy("platform/telemetry", "telemetry", under("dashboards", "alerts")); err != nil {
			return err
		}
		// In Grafana's own file, so a change to one restarts it (see check).
		dir := filepath.Join(p.Root, "platform", "telemetry")
		boards, err := dashboards(filepath.Join(dir, "dashboards"))
		if err != nil {
			return err
		}
		rules, err := alerts(filepath.Join(dir, "alerts"))
		if err != nil {
			return err
		}
		p.stage["telemetry/grafana.yaml"] += boards + rules
		if !p.Agents { // while there is only its sign-in
			delete(p.stage, "telemetry/agents.yaml")
		}
	}
	// It takes memory on every node, and without telemetry nobody would see what it reports.
	if p.Tetragon && p.Telemetry {
		if err := p.copy("platform/tetragon", "tetragon", nil); err != nil {
			return err
		}
	} else {
		delete(p.stage, "hub/addons/tetragon.yaml")
	}
	var about struct{ Keep map[string]string }
	if err := render.ReadYAML(filepath.Join(p.Root, "platform", "inventory", "telemetry.yaml"), &about); err != nil {
		return err
	}
	for _, kind := range []string{"logs", "traces", "metrics"} {
		if !hours.MatchString(about.Keep[kind]) { // 0 would keep everything forever
			return fmt.Errorf("platform/inventory/telemetry.yaml: keep.%s must be whole hours, like 24h", kind)
		}
		p.replace("${KEEP_"+strings.ToUpper(kind)+"}", about.Keep[kind])
	}
	return nil
}

func (p *publisher) environments() error {
	for _, c := range p.clusters {
		text, err := environment(p.Options.Options, c, p.regions)
		if err != nil {
			return err
		}
		p.stage["hub/environments/"+c.Name+".yaml"] = text
	}
	return nil
}

// values adds the settings of Argo CD's and Crossplane's charts (platform/hub/addons). After the check, as they aren't cluster objects.
func (p *publisher) values() error {
	if err := p.copy("local/values", "values", func(in string) bool { return strings.Contains(in, "/") || path.Ext(in) != ".yaml" }); err != nil {
		return err
	}
	if p.ClientID != "" {
		const file = "values/argocd-values.yaml"
		docs, err := p.docs(file)
		if err != nil {
			return err
		}
		if len(docs) != 1 {
			return fmt.Errorf("platform/%s: not one document", file)
		}
		roles := value(docs[0], "configs", "rbac", "policy.csv")
		for name := range strings.SplitSeq(p.Admins, ",") {
			roles += "g, " + name + ", role:admin\n"
		}
		if err := set(docs[0], roles, "configs", "rbac", "policy.csv"); err != nil {
			return err
		}
		if p.stage[file], err = encode(docs); err != nil {
			return err
		}
	}
	// Extras of this site (.local/local.mk) are one more file, or Argo CD would undo them. Later ones win, as with helm -f.
	for name, files := range map[string][]string{"argocd": p.ArgoCDValues, "crossplane": p.CrossplaneValues} {
		if len(files) == 0 {
			continue
		}
		merged, err := render.MergeFiles(files)
		if err != nil {
			return fmt.Errorf("can't merge the extra values: %w", err)
		}
		text, err := yaml.Marshal(merged)
		if err != nil {
			return err
		}
		p.stage["values/"+name+"-site.yaml"] = string(text)
	}
	return nil
}
