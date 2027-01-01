package publish

import (
	"path/filepath"
	"strings"
	"testing"

	"stonekey.xyz/cli/internal/render"
)

const root = "../../.."

func put(t *testing.T, file, text string) {
	t.Helper()
	if err := write(file, text); err != nil {
		t.Fatal(err)
	}
}

func fails(t *testing.T, err error, want string) {
	t.Helper()
	if want == "" && err != nil || want != "" && (err == nil || !strings.Contains(err.Error(), want)) {
		t.Errorf("got error %v, want %q", err, want)
	}
}

func TestEnvironment(t *testing.T) {
	regions := map[string]render.Region{"eu": {Providers: map[string]string{"kind": "eu-central-1", "gke": "europe-west3"}}}
	tests := map[string]struct {
		c    render.Cluster
		want string // a line
		err  string
	}{
		"a local one":      {render.Cluster{Provider: "kind", Region: "eu", Storage: "s3"}, `  storageEndpoint: "` + awsEmulator + `"`, ""},
		"Google's":         {render.Cluster{Provider: "gke", Region: "eu", Storage: "gcs"}, "  storageProviderConfig: gcp", ""},
		"unknown storage":  {render.Cluster{Provider: "gke", Region: "eu", Storage: "nfs"}, "", "unknown storage 'nfs'"},
		"Google's on kind": {render.Cluster{Provider: "kind", Region: "eu", Storage: "gcs"}, "", "kind clusters support storage"},
		"no region":        {render.Cluster{Provider: "kind", Region: "mars", Storage: "s3"}, "", "no kind mapping for region 'mars'"},
		"the server's own": {render.Cluster{Provider: "kind", Region: "eu", Storage: "s3-compatible"}, `  storageEndpoint: "` + s3Compatible + `"`, ""},
		"not its own":      {render.Cluster{Provider: "kind", Region: "us", Storage: "s3-compatible"}, "", "S3-compatible server's region"},
		"a project's number": {render.Cluster{Provider: "gke", Region: "eu", Storage: "gcs", Project: &struct {
			ID     string `yaml:"id"`
			Number string `yaml:"number"`
		}{"p", "1000"}}, `  projectNumber: "1000"`, ""},
	}
	regions["us"] = render.Region{Providers: map[string]string{"kind": "us-east-1"}}
	for name, tt := range tests {
		t.Run(name, func(t *testing.T) {
			tt.c.Name = "one"
			got, err := environment(render.Options{Root: root}, tt.c, regions)
			fails(t, err, tt.err)
			if err == nil && !strings.Contains(got, "\n"+tt.want+"\n") {
				t.Errorf("no line %q in\n%s", tt.want, got)
			}
			if _, err := parse(got); err != nil {
				t.Error(err)
			}
		})
	}
}

func TestLocalCluster(t *testing.T) {
	for version, want := range map[string]string{"1.35.8": "", "1.35": "must be an exact version", "": "must be an exact version", "1.99.0": "no machine image for Kubernetes 1.99.0"} {
		_, err := localCluster(root, render.Cluster{Name: "a", Kubernetes: version})
		fails(t, err, want)
	}
}

// What the hub registers it with.
func TestRegistration(t *testing.T) {
	text, err := localCluster(root, render.Cluster{Name: "a", Kubernetes: "1.35.8", Without: []string{"telemetry", "tetragon"}})
	fails(t, err, "")
	docs, err := parse(text)
	fails(t, err, "")
	registered := false
	for _, d := range docs {
		if value(d, "kind") == "Role" {
			for _, rule := range get(d, "rules").Content {
				if get(rule, "resourceNames") == nil && (len(get(rule, "verbs").Content) != 1 || get(rule, "verbs").Content[0].Value != "create") {
					t.Errorf("%s may do more than create with any Secret", value(d, "metadata", "name"))
				}
			}
		}
		if value(d, "kind") != "RegisteredCluster" {
			continue
		}
		registered = true
		if got := value(d, "metadata", "name") + " " + value(d, "spec", "server"); got != "a https://a-lb:7443" {
			t.Errorf("registered as %s", got)
		}
		if got := get(d, "spec", "without"); got == nil || len(got.Content) != 2 {
			t.Errorf("leaves out %v, want two", got)
		}
	}
	if !registered {
		t.Errorf("nothing registers it:\n%s", text)
	}
}

// The names of the templates are from their text. Another name replaces every machine, and the same one for another text changes none.
func TestClass(t *testing.T) {
	name := func(policy string) string {
		dir := t.TempDir()
		put(t, filepath.Join(dir, "local", "kind", "audit-policy.yaml"), policy)
		text, err := class(dir)
		if err != nil {
			t.Fatal(err)
		}
		docs, err := parse(text)
		if err != nil || strings.Contains(text, "HASH") || strings.Contains(text, "AUDIT_POLICY") {
			t.Fatalf("not filled in, or not YAML: %v", err)
		}
		return value(docs[1], "metadata", "name")
	}
	a := name("rules: []\n")
	if a != name("rules: []\n") || a == name("rules: [] #\n") {
		t.Errorf("the name %s isn't from the text", a)
	}
}

// Nobody would notice a panel or an alert that asks something else than its file says.
func TestGrafana(t *testing.T) {
	dir := t.TempDir()
	put(t, filepath.Join(dir, "dashboards", "everyone", "services.yaml"), "title: S\npanels: [{ title: up, query: 'a < 1' }, { title: log, logs: b, type: stat }]")
	put(t, filepath.Join(dir, "dashboards", "vendor", "v.json"), `{ "id": 7, "title": "V", "big": 12345678901234567890 }`)
	put(t, filepath.Join(dir, "alerts", "everyone.yaml"), "[{ name: n, panel: up, for: 1m, says: s, do: d }]")
	put(t, filepath.Join(dir, "alerts", "platform.yaml"), "[{ name: n, query: q, from: audit, level: act now, for: 1m, says: s, do: d }]")
	boards, err := dashboards(filepath.Join(dir, "dashboards"))
	fails(t, err, "")
	rules, err := alerts(filepath.Join(dir, "alerts"))
	fails(t, err, "")
	for in, want := range map[string][]string{
		boards: {"  everyone.services.json: |\n    {", `"expr":"a < 1"`, `"uid":"mimir"`, `"expr":"b"`, `"uid":"loki"`, `"instant":true`, "  platform.vendor-v.json: |\n", `"title":"V (official)"`, `12345678901234567890`},
		rules:  {`"expr":"-(a < 1) > 0"`, `"datasourceUid":"mimir"`, `"datasourceUid":"audit"`, `"level":"act now"`, "act now{{ else }}look today"},
	} {
		for _, w := range want {
			if !strings.Contains(in, w) {
				t.Errorf("no %s in\n%s", w, in)
			}
		}
		if _, err := parse(in); err != nil || strings.Contains(in, `"id":7`) {
			t.Errorf("not YAML, or a vendor's id is still there: %v", err)
		}
	}
}

func TestSet(t *testing.T) {
	docs, err := parse("# why\nkind: A\nlist: [1]\n---\nkind: B\n")
	fails(t, err, "")
	fails(t, add(docs[0], 2, "list"), "")
	fails(t, add(docs[1], 2, "list"), "no list")
	fails(t, set(docs[1], "x", "spec", "deep"), "")
	fails(t, set(docs[1], "x", "kind", "deep"), "not in a map")
	if got, err := encode(docs); err != nil || got != "# why\nkind: A\nlist: [1, 2]\n---\nkind: B\nspec:\n  deep: x\n" {
		t.Errorf("encode() = %q, %v", got, err)
	}
}
