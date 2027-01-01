package publish

import (
	"os"
	"path/filepath"
	"testing"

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
