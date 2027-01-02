package publish

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"go.yaml.in/yaml/v3"

	"stonekey.xyz/cli/internal/render"
)

// checkout is a copy of what publish reads, with the real files.
func checkout(t *testing.T) Options {
	t.Helper()
	dir := t.TempDir()
	for _, in := range []string{"platform", "claims", "local/emulators", "local/kind", "local/machines", "local/storage", "local/values"} {
		if err := os.CopyFS(filepath.Join(dir, in), os.DirFS(filepath.Join(root, in))); err != nil {
			t.Fatal(err)
		}
	}
	inventory := filepath.Join(dir, "platform", "inventory")
	return Options{Telemetry: true, Options: render.Options{
		Root: dir, GitOpsDir: filepath.Join(t.TempDir(), "gitops"), NoCommit: true,
		Inventory: filepath.Join(inventory, "clusters.yaml"), Regions: filepath.Join(inventory, "regions.yaml"),
	}}
}

// What Argo CD would delete if half of it was there: a mistake has to leave everything as it was.
func TestRefused(t *testing.T) {
	tests := map[string]struct{ file, text, want string }{
		"not a cluster object":  {"platform/workload/bad.yaml", "just: values", "platform/workload/bad.yaml: document 0 has no apiVersion/kind"},
		"a package's metadata":  {"platform/workload/bad.yaml", "{ apiVersion: meta.pkg.crossplane.io/v1, kind: Configuration }", "package metadata (Configuration)"},
		"not YAML":              {"platform/workload/bad.yaml", "a: [", "not valid YAML"},
		"a placeholder":         {"platform/workload/bad.yaml", `{ apiVersion: v1, kind: ConfigMap, data: { url: "http://${SOME_HOST}/" } }`, "unsubstituted placeholder: http://${SOME_HOST}/"},
		"yml":                   {"platform/workload/extra.yml", "", "platform/workload/extra.yml: use .yaml"},
		"a claim without steps": {"claims/queue/definition.yaml", "", "claims/queue needs definition.yaml and a composition"},
		"kept forever":          {"platform/inventory/telemetry.yaml", "keep: { logs: 24h, traces: 0h, metrics: 24h }", "keep.traces must be whole hours"},
		"a panel without query": {"platform/telemetry/dashboards/everyone/a.yaml", "{ title: a, panels: [{ title: b }] }", "a.yaml: every panel needs a title"},
		"an alert without do":   {"platform/telemetry/alerts/platform.yaml", "[{ name: a, query: b, for: 1m, says: c }]", "platform.yaml: every alert needs"},
		"an alert on no panel":  {"platform/telemetry/alerts/platform.yaml", "[{ name: a, panel: gone, for: 1m, says: c, do: d }]", "platform.yaml: every alert needs"},
	}
	for name, tt := range tests {
		t.Run(name, func(t *testing.T) {
			o := checkout(t)
			put(t, filepath.Join(o.Root, tt.file), tt.text)
			before := filepath.Join(o.GitOpsDir, "platform", "before")
			put(t, before, "")
			fails(t, Run(t.Context(), o), tt.want)
			if all, err := os.ReadDir(filepath.Dir(before)); err != nil || len(all) != 1 {
				t.Errorf("the repository was changed: %v %v", all, err)
			}
		})
	}
}

func TestHub(t *testing.T) {
	o := checkout(t)
	o.Hub = "nobody"
	fails(t, Run(t.Context(), o), "no cluster has hub: nobody")
	// Its files have local test tokens in them.
	o.Hub, o.NoCommit = "hub-production", false
	fails(t, Run(t.Context(), o), "hub-production is not a local hub")
	o.Hub, o.ClientID, o.Admins = "", "Iv1.abc", "alice, role:x"
	o.NoCommit = true
	fails(t, Run(t.Context(), o), "PLATFORM_ADMINS")
}

// Off for what this machine renders and for what GitHub delivers. Its claims stay, so its data does.
func TestOff(t *testing.T) {
	o := checkout(t)
	o.GitHub, o.Off = true, []string{"org/repo/api"}
	fails(t, Run(t.Context(), o), "")
	for file, prefix := range map[string]string{"root-apps.yaml": "", "from-github.yaml": "github-"} {
		text, err := os.ReadFile(filepath.Join(o.GitOpsDir, "platform", "hub", file))
		if err != nil {
			t.Fatal(err)
		}
		docs, err := parse(string(text))
		if err != nil {
			t.Fatal(err)
		}
		found := 0
		for _, d := range docs {
			out, err := encode([]*yaml.Node{d})
			if err != nil {
				t.Fatal(err)
			}
			if !strings.Contains(out, "org/repo/api") {
				continue
			}
			found++
			if name := value(d, "metadata", "name"); name != prefix+"services" || !strings.Contains(out, "{{ .name }}/org/repo/api\n") {
				t.Errorf("%s: %s leaves it out:\n%s", file, name, out)
			}
		}
		if found != 1 {
			t.Errorf("%s: left out in %d places, want 1", file, found)
		}
	}
	for _, bad := range []string{"api", "org/repo", "org/repo/*", "Org/repo/api", "org/../api/x"} {
		o.Off = []string{bad}
		fails(t, Run(t.Context(), o), "must be <org>/<repo>/<service>")
	}
}

// A project that reads what this machine renders also reads what GitHub delivers, and one that doesn't stays as it is.
func TestGitHubSources(t *testing.T) {
	o := checkout(t)
	o.GitHub = true
	file := filepath.Join(o.Root, "platform", "bootstrap", "root-apps.yaml")
	text, err := os.ReadFile(file)
	if err != nil {
		t.Fatal(err)
	}
	text = append(text, []byte("---\n{ apiVersion: argoproj.io/v1alpha1, kind: AppProject, metadata: { name: another }, spec: { sourceRepos: [\"${GITOPS_URL}\"] } }\n"+
		"---\n{ apiVersion: argoproj.io/v1alpha1, kind: ApplicationSet, metadata: { name: some }, spec: { template: { metadata: { name: \"${HUB}--databases--{{ .name }}\" } } } }\n")...)
	if err := os.WriteFile(file, text, 0o644); err != nil {
		t.Fatal(err)
	}
	fails(t, Run(t.Context(), o), "")
	if text, err = os.ReadFile(filepath.Join(o.GitOpsDir, "platform", "hub", "root-apps.yaml")); err != nil {
		t.Fatal(err)
	}
	// A cluster's databases from both are two applications, so they need two names.
	github, err := os.ReadFile(filepath.Join(o.GitOpsDir, "platform", "hub", "from-github.yaml"))
	if err != nil || !strings.Contains(string(github), "--github-databases--{{ .name }}") || strings.Contains(string(github), "hub--databases--") {
		t.Errorf("the applications for GitHub's databases have no name of their own: %v", err)
	}
	docs, err := parse(string(text))
	if err != nil {
		t.Fatal(err)
	}
	got := map[string]bool{}
	for _, d := range docs {
		if value(d, "kind") == "AppProject" {
			got[value(d, "metadata", "name")] = slices.ContainsFunc(items(d, "spec", "sourceRepos"), func(r *yaml.Node) bool { return strings.HasSuffix(r.Value, "-deploy") })
		}
	}
	for name, want := range map[string]bool{"platform": true, "buckets": true, "another": true, "default": false} {
		if github, ok := got[name]; !ok || github != want {
			t.Errorf("%s: reads GitHub's: %v, want %v (found: %v)", name, github, want, ok)
		}
	}
}
