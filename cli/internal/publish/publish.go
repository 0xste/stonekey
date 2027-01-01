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
	"regexp"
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

// containing lists the files under a path with this text in them.
func (p *publisher) containing(dir, text string) []string {
	return slices.DeleteFunc(slices.Sorted(maps.Keys(p.stage)), func(f string) bool {
		return !strings.HasPrefix(f, dir) || !strings.Contains(p.stage[f], text)
	})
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

// trustLaptop makes kind clusters trust images signed by this machine too, next to our build on GitHub, if it has a key.
func (p *publisher) trustLaptop() error {
	key, err := os.ReadFile(filepath.Join(filepath.Dir(p.GitOpsDir), "signing", "cosign.pub"))
	if errors.Is(err, fs.ErrNotExist) || err == nil && len(key) == 0 {
		return nil
	} else if err != nil {
		return err
	}
	return p.edit("workload/policies/image-build.yaml", "", []string{"ImageValidatingPolicy", "NamespacedImageValidatingPolicy"}, func(d *yaml.Node) error {
		var laptop yaml.Node
		err := laptop.Encode(object{"name": "laptop", "cosign": object{
			"key": object{"data": strings.TrimRight(string(key), "\n")}, "ctlog": object{"insecureIgnoreTlog": true, "insecureIgnoreSCT": true}}})
		if err != nil {
			return err
		}
		attestors := get(d, "spec", "attestors")
		if attestors == nil {
			return errors.New("no attestors")
		}
		attestors.Content = slices.Insert(attestors.Content, 0, &laptop)
		for _, v := range items(d, "spec", "validations") {
			if e := get(v, "expression"); e != nil {
				e.Value = strings.ReplaceAll(e.Value, "[attestors", "[attestors.laptop, attestors")
			}
		}
		return set(d, true, "spec", "credentials", "allowInsecureRegistry")
	})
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

func (p *publisher) replace(old, new string) {
	for f, text := range p.stage {
		p.stage[f] = strings.ReplaceAll(text, old, new)
	}
}

const rootApps = "hub/root-apps.yaml"

// sources says where Argo CD reads from, and whose images are trusted.
func (p *publisher) sources() error {
	// Only the buckets of its own environments, never another hub's.
	var buckets []object
	for _, c := range p.clusters {
		if dir := (object{"path": "clusters/" + c.Provider + "/" + c.Env + "/*/_buckets"}); !slices.ContainsFunc(buckets, func(b object) bool { return b["path"] == dir["path"] }) {
			buckets = append(buckets, dir)
		}
	}
	slices.SortFunc(buckets, func(a, b object) int { return strings.Compare(a["path"].(string), b["path"].(string)) })
	err := p.edit(rootApps, "buckets", []string{"ApplicationSet"}, func(d *yaml.Node) error {
		generators := items(d, "spec", "generators")
		if len(generators) == 0 {
			return errors.New("buckets has no generator")
		}
		return set(generators[0], buckets, "git", "directories")
	})
	if err != nil {
		return err
	}
	if err := p.edit(rootApps, "services", []string{"ApplicationSet"}, p.leaveOut); err != nil {
		return err
	}
	platform, err := render.PlatformRepository(p.Root)
	if err != nil {
		return err
	}
	// The same ApplicationSets once more, for the repository on GitHub (docs/platform/github-delivery.md).
	if p.GitHub {
		url := "https://github.com/" + platform + "-deploy"
		docs, err := p.docs(rootApps)
		if err != nil {
			return err
		}
		docs = slices.DeleteFunc(docs, func(d *yaml.Node) bool {
			return value(d, "kind") != "ApplicationSet" || value(d, "metadata", "name") == "platform-workload"
		})
		for _, d := range docs {
			if err := set(d, "github-"+value(d, "metadata", "name"), "metadata", "name"); err != nil {
				return err
			}
		}
		text, err := encode(docs)
		if err != nil {
			return err
		}
		p.stage["hub/from-github.yaml"] = strings.NewReplacer("${GITOPS_URL}", url, "--buckets--", "--github-buckets--").Replace(text)
		for _, project := range []string{"platform", "buckets"} {
			if err := p.edit(rootApps, project, []string{"AppProject"}, func(d *yaml.Node) error { return add(d, url, "spec", "sourceRepos") }); err != nil {
				return err
			}
		}
	}
	p.replace("${GITOPS_URL}", p.hub.Git)
	p.replace("${HUB}", p.hub.Name)
	p.replace("${BUILD_ISSUER}", render.BuildIssuer)
	p.replace("${BUILD_WORKFLOW}", render.BuildWorkflow(platform))
	return nil
}

var service = regexp.MustCompile(`^[a-z0-9-]+/[a-z0-9._-]+/[a-z0-9-]+$`)

// leaveOut makes the hub skip the folders of services that are switched off (docs/platform/where-a-service-runs.md). It then removes their pods.
// It looks for claims by themselves, so those and their data stay.
func (p *publisher) leaveOut(d *yaml.Node) error {
	for _, generator := range items(d, "spec", "generators") {
		for _, g := range items(generator, "matrix", "generators") {
			dirs := items(g, "git", "directories")
			if len(dirs) == 0 {
				continue
			}
			every, ok := strings.CutSuffix(value(dirs[0], "path"), "/*/*/*")
			if !ok {
				return errors.New("services: the first folder has to end in /*/*/*")
			}
			for _, off := range p.Off {
				if !service.MatchString(off) {
					return fmt.Errorf("SERVICES_OFF: '%s' must be <org>/<repo>/<service>, in lower case", off)
				}
				if err := add(g, object{"path": every + "/" + off, "exclude": true}, "git", "directories"); err != nil {
					return err
				}
			}
			return nil
		}
	}
	return errors.New("services: no folders to leave one out of")
}

var (
	clientID = regexp.MustCompile(`^[A-Za-z0-9._-]+$`)
	names    = regexp.MustCompile(`^[A-Za-z0-9-]+(,[A-Za-z0-9-]+)*$`)
)

// signIn adds real GitHub sign-in next to the made-up people, and the platform's own admins (local/scripts/github-sign-in.sh).
func (p *publisher) signIn() error {
	if p.ClientID == "" {
		return nil
	}
	if !clientID.MatchString(p.ClientID) {
		return errors.New("GITHUB_CLIENT_ID: not a client ID")
	}
	if !names.MatchString(p.Admins) {
		return errors.New("PLATFORM_ADMINS: want GitHub names, like alice,bob")
	}
	err := p.edit("hub/emulators/dex/dex.yaml", "", []string{"ConfigMap"}, func(d *yaml.Node) error {
		config := get(d, "data", "config.yaml")
		if config == nil {
			return nil
		}
		docs, err := parse(config.Value)
		if err != nil || len(docs) != 1 {
			return errors.Join(errors.New("config.yaml: not one YAML document"), err)
		}
		// With every organisation and team, as people's access comes from the names in CODEOWNERS.
		err = set(docs[0], []object{{"type": "github", "id": "github", "name": "GitHub", "config": object{
			"clientID": p.ClientID, "clientSecret": "$GITHUB_CLIENT_SECRET", "redirectURI": value(docs[0], "issuer") + "/callback",
			"loadAllGroups": true, "teamNameField": "slug"}}}, "connectors")
		if err != nil {
			return err
		}
		config.Value, err = encode(docs)
		return err
	})
	if err != nil {
		return err
	}
	for _, file := range []string{"telemetry/grafana.yaml", "telemetry/agents.yaml"} {
		if _, ok := p.stage[file]; !ok {
			continue
		}
		err := p.edit(file, "", []string{"Deployment"}, func(d *yaml.Node) error {
			for _, c := range items(d, "spec", "template", "spec", "containers") {
				if name := value(c, "name"); name != "workspaces" && name != "members" {
					continue
				}
				for _, e := range items(c, "env") {
					if value(e, "name") == "ADMINS" {
						get(e, "value").Value += "," + p.Admins
					}
				}
			}
			return nil
		})
		if err != nil {
			return err
		}
	}
	return p.edit("workload/traffic-map/proxy.yaml", "", []string{"Deployment"}, func(d *yaml.Node) error {
		containers := items(d, "spec", "template", "spec", "containers")
		if len(containers) == 0 {
			return errors.New("no containers")
		}
		for name := range strings.SplitSeq(p.Admins, ",") {
			if err := add(containers[0], "--allowed-group="+name, "args"); err != nil {
				return err
			}
		}
		return nil
	})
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
