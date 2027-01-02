package render

import (
	"io"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// testRenderer reads the platform's real files, apart from the inventory, and a service with these files. One that says nothing of its
// placement runs everywhere.
func testRenderer(t *testing.T, files map[string]string) *renderer {
	t.Helper()
	root, err := filepath.Abs("../../..")
	if err != nil {
		t.Fatal(err)
	}
	in := filepath.Join(root, "platform", "inventory")
	o := Options{
		Root: root, ServiceDir: filepath.Join(t.TempDir(), ".stonekey", "api"), Repository: "Team/Shop", RepositoryID: "7",
		Inventory: filepath.Join("testdata", "clusters.yaml"), Regions: filepath.Join(in, "regions.yaml"), Quotas: filepath.Join(in, "quotas.yaml"),
		Stderr: io.Discard,
	}
	if general := files["values.yaml"]; !strings.Contains(general, "placement:") {
		all := map[string]string{}
		for _, env := range []string{"development", "beta", "acceptance", "production"} {
			all[env+"/values.yaml"] = ""
		}
		maps.Copy(all, files)
		all["values.yaml"] = "placement: { providers: ['*'] }\n" + general
		files = all
	}
	for name, text := range files {
		f := filepath.Join(o.ServiceDir, name)
		if err := os.MkdirAll(filepath.Dir(f), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(f, []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	p, err := loadPlatform(o)
	if err != nil {
		t.Fatal(err)
	}
	return &renderer{Options: o, platform: p, old: tree{}}
}

// fails checks for an error that says want, or for none if want is empty.
func fails(t *testing.T, err error, want string) {
	t.Helper()
	if want == "" && err != nil || want != "" && (err == nil || !strings.Contains(err.Error(), want)) {
		t.Errorf("got error %v, want %q", err, want)
	}
}

func TestPlace(t *testing.T) {
	const kind, regional = "placement: { providers: [kind] }", `placement: { regions: [us-east], regionalUnlock: "data stays there" }`
	tests := map[string]struct {
		files     map[string]string
		providers []string // rendered now
		want      string   // clusters
		err       string
	}{
		"everywhere":                      {files: map[string]string{"values.yaml": ""}, want: "kind-dev eks-beta-eu eks-beta-us kind-acc eks-prod kind-us kind-eu"},
		"only where it asks":              {files: map[string]string{"values.yaml": kind, "acceptance/values.yaml": ""}, want: "kind-acc"},
		"every provider":                  {files: map[string]string{"values.yaml": `placement: { providers: ["*"] }`, "development/values.yaml": ""}, want: "kind-dev"},
		"only one provider now":           {files: map[string]string{"values.yaml": ""}, providers: []string{"eks"}, want: "eks-beta-eu eks-beta-us eks-prod"},
		"one region, with a reason":       {files: map[string]string{"values.yaml": kind, "acceptance/values.yaml": "", "production/values.yaml": regional}, want: "kind-acc kind-us"},
		"one region, without":             {files: map[string]string{"values.yaml": "", "production/values.yaml": "placement: { regions: [us-east] }"}, err: "needs placement.regionalUnlock"},
		"global and a region":             {files: map[string]string{"values.yaml": "placement: { providers: [kind], regions: [global, us-east] }", "acceptance/values.yaml": ""}, err: "mixes 'global'"},
		"a region it isn't in":            {files: map[string]string{"values.yaml": "", "production/values.yaml": regional, "production/eu-central/values.yaml": ""}, err: "isn't placed in"},
		"an unknown region":               {files: map[string]string{"values.yaml": "", "production/values.yaml": "placement: { regions: [moon], regionalUnlock: x }"}, err: "'moon' is not in the registry"},
		"an unknown environment":          {files: map[string]string{"values.yaml": "", "prod/values.yaml": ""}, err: "unknown environment"},
		"no environment":                  {files: map[string]string{"values.yaml": kind}, err: "no environment to run in"},
		"production without acceptance":   {files: map[string]string{"values.yaml": kind, "production/values.yaml": ""}, err: "healthy there first"},
		"without kind":                    {files: map[string]string{"values.yaml": "placement: { providers: [eks] }", "acceptance/values.yaml": ""}, err: "kind has to be one"},
		"an unknown provider":             {files: map[string]string{"values.yaml": "placement: { providers: [kind, azure] }", "acceptance/values.yaml": ""}, err: "'azure' isn't one of"},
		"an empty list":                   {files: map[string]string{"values.yaml": "placement: { providers: [] }", "acceptance/values.yaml": ""}, err: "has to say where the service runs"},
		"no list":                         {files: map[string]string{"values.yaml": "placement: { regions: [global] }", "acceptance/values.yaml": ""}, err: "has to say where the service runs"},
		"providers in an environment":     {files: map[string]string{"values.yaml": kind, "acceptance/values.yaml": kind}, err: "can only be listed in"},
		"placement in a region":           {files: map[string]string{"values.yaml": "", "acceptance/eu-central/values.yaml": regional}, err: "can only be set for the whole service"},
		"the same key twice":              {files: map[string]string{"values.yaml": "a: 1\na: 2"}, err: "already defined"},
		"claims are not an environment":   {files: map[string]string{"values.yaml": kind, "acceptance/values.yaml": "", "claims/bucket.yaml": ""}, want: "kind-acc"},
		"an environment without clusters": {files: map[string]string{"values.yaml": kind, "beta/values.yaml": ""}, err: "no cluster of kind hosts"},
	}
	for name, tt := range tests {
		t.Run(name, func(t *testing.T) {
			r := testRenderer(t, tt.files)
			r.service, r.Providers = &service{name: "api", repository: "team/shop"}, tt.providers
			p, err := r.place()
			fails(t, err, tt.err)
			if err != nil {
				return
			}
			var got []string
			for _, c := range p.targets {
				got = append(got, c.Name)
			}
			if strings.Join(got, " ") != tt.want {
				t.Errorf("place() = %v, want %s", got, tt.want)
			}
		})
	}
}

// A cluster with a list of tenants takes no other repository.
func TestPlaceOnlyListedTenants(t *testing.T) {
	r := testRenderer(t, map[string]string{"values.yaml": "placement: { providers: [kind] }", "acceptance/values.yaml": ""})
	r.service = &service{name: "api", repository: "team/other"}
	_, err := r.place()
	fails(t, err, "hosts team/other")
}

func TestReadService(t *testing.T) {
	setup := func(id string) string {
		return "metadata:\n  annotations:\n    stonekey.xyz/repository-id: \"" + id + "\"\n"
	}
	tests := map[string]struct {
		folder, repository, id string
		old                    tree
		want, err              string
	}{
		"in lower case":             {"api", "Team/Shop", "7", nil, "team/shop team--shop", ""},
		"renamed, keeps its name":   {"api", "team/new", "7", tree{"clusters/_hub/h/tenants/team--shop/_tenant.yaml": setup("7")}, "team/shop team--shop", ""},
		"a name somebody else has":  {"api", "team/shop", "8", tree{"clusters/_hub/h/tenants/team--shop/_tenant.yaml": setup("7")}, "", "belongs to repository ID 7"},
		"as long as a new one goes": {"api", "team/" + strings.Repeat("a", 47), "7", nil, "team/" + strings.Repeat("a", 47) + " team--" + strings.Repeat("a", 47), ""},
		"too long for a database":   {"api", "team/" + strings.Repeat("a", 48), "7", nil, "", "at most 52 characters"},
		"long, and here already":    {"api", "team/" + strings.Repeat("a", 57), "7", tree{"clusters/_hub/h/tenants/team--" + strings.Repeat("a", 57) + "/_tenant.yaml": setup("7")}, "team/" + strings.Repeat("a", 57) + " team--" + strings.Repeat("a", 57), ""},
		"two dashes":                {"api", "team/a--b", "7", nil, "", "single dashes"},
		"a service with a dot":      {"a.b", "team/shop", "7", nil, "", "service name 'a.b'"},
		"no number":                 {"api", "team/shop", "7; x", nil, "", "must be a number"},
	}
	for name, tt := range tests {
		t.Run(name, func(t *testing.T) {
			r := &renderer{Options: Options{ServiceDir: "/repo/.stonekey/" + tt.folder, Repository: tt.repository, RepositoryID: tt.id, Stderr: io.Discard}, old: tt.old}
			s, err := r.readService(t.Context())
			fails(t, err, tt.err)
			if err == nil && s.repository+" "+s.namespace != tt.want {
				t.Errorf("readService() = %+v, want %s", s, tt.want)
			}
		})
	}
	r := &renderer{Options: Options{ServiceDir: "/repo/services/api", Repository: "team/shop"}}
	_, err := r.readService(t.Context())
	fails(t, err, "a service is a folder in .stonekey/")
}

func TestOriginURL(t *testing.T) {
	for _, url := range []string{"git@example.com:org/repo.git", "https://example.com/org/repo", "ssh://git@example.com:22/org/repo.git/"} {
		if m := originURL.FindStringSubmatch(url); m == nil || m[1] != "org/repo" {
			t.Errorf("%s gives %q, want org/repo", url, m)
		}
	}
}

func TestCheckPlatform(t *testing.T) {
	good := testRenderer(t, nil).platform
	tests := map[string]struct {
		change func(c *Cluster)
		err    string
	}{
		"as it is":               {func(*Cluster) {}, ""},
		"no storage":             {func(c *Cluster) { c.Storage = "" }, "needs storage"},
		"an unknown region":      {func(c *Cluster) { c.Region = "moon" }, "unknown region"},
		"a region without it":    {func(c *Cluster) { c.Provider = "azure" }, "has no mapping"},
		"no hub":                 {func(c *Cluster) { c.Hub = "nobody" }, "needs hub"},
		"Google without project": {func(c *Cluster) { c.Storage = "gcs" }, "needs project"},
	}
	for name, tt := range tests {
		t.Run(name, func(t *testing.T) {
			p := *good
			p.clusters = slices.Clone(good.clusters)
			tt.change(&p.clusters[len(p.clusters)-1])
			fails(t, p.check(), tt.err)
		})
	}
}

// The platform's own inventory is one it accepts.
func TestLoadPlatform(t *testing.T) {
	r := testRenderer(t, nil)
	r.Inventory = filepath.Join(r.Root, "platform", "inventory", "clusters.yaml")
	_, err := loadPlatform(r.Options)
	fails(t, err, "")
}

func TestReadTree(t *testing.T) {
	dir := t.TempDir()
	for _, f := range []string{"LOCK", "README.md", ".git/config", "platform/x.yaml", "clusters/eks/LOCK", "clusters/eks/a.yaml"} {
		if err := os.MkdirAll(filepath.Dir(filepath.Join(dir, f)), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, f), nil, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	got, err := readTree(dir)
	fails(t, err, "")
	if want := []string{"LOCK", "clusters/eks/LOCK", "clusters/eks/a.yaml"}; !slices.Equal(got.paths(), want) {
		t.Errorf("readTree() = %v, want %v", got.paths(), want)
	}
	if got, err := readTree(filepath.Join(dir, "none")); err != nil || len(got) != 0 {
		t.Errorf("readTree() of no folder = %v, %v, want nothing", got, err)
	}
}

func TestLockOver(t *testing.T) {
	tr := tree{"clusters/eks/production/LOCK": "", "clusters/eks/production/us-east/c/team/a/api/workload.yaml": ""}
	if got := tr.lockOver("clusters/eks/production/us-east/c/team/a/api/workload.yaml"); got != "clusters/eks/production/LOCK" {
		t.Errorf("lockOver() = %q", got)
	}
	if got := tr.lockOver("clusters/eks/development/eu-west/c/team/a/api/workload.yaml"); got != "" {
		t.Errorf("lockOver() = %q, want none", got)
	}
}
