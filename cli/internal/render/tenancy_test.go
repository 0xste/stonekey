package render

import (
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"
)

const bucket = "apiVersion: platform.stonekey.xyz/v1alpha1\nkind: Bucket\nmetadata: { name: assets, annotations: { steer: argo }, finalizers: [x] }\nspec: { crossplane: { x: y } }\n"

func TestClaims(t *testing.T) {
	dir := "clusters/kind/acceptance/eu-central/kind-acc/team/shop/"
	tests := map[string]struct {
		files map[string]string
		old   tree
		want  int
		err   string
	}{
		"none":                        {nil, nil, 0, ""},
		"one":                         {map[string]string{"claims/b.yaml": bucket}, nil, 1, ""},
		"replaced for an environment": {map[string]string{"claims/b.yaml": bucket, "acceptance/claims/b.yaml": bucket}, nil, 1, ""},
		"the same name in two files":  {map[string]string{"claims/b.yaml": bucket, "claims/c.yaml": bucket}, nil, 0, "more than one claim is named"},
		"not a claim":                 {map[string]string{"claims/b.yaml": strings.Replace(bucket, "Bucket", "StoredBucket", 1)}, nil, 0, "is not a claim"},
		"a Kubernetes object":         {map[string]string{"claims/b.yaml": "apiVersion: v1\nkind: Secret\nmetadata: { name: x }"}, nil, 0, "is not a claim"},
		"a second, hidden document":   {map[string]string{"claims/b.yaml": bucket + "---\napiVersion: v1\nkind: Pod"}, nil, 0, "is not a claim"},
		"a name that isn't one":       {map[string]string{"claims/b.yaml": strings.Replace(bucket, "assets", `"a/../b"`, 1)}, nil, 0, "must be letters"},
		"a name that is too long":     {map[string]string{"claims/b.yaml": strings.Replace(bucket, "assets", strings.Repeat("a", 54), 1)}, nil, 0, "max 63"},
		"another service's":           {map[string]string{"claims/b.yaml": bucket}, tree{dir + "web/claims/x.yaml": "kind: Bucket\nmetadata: { labels: { stonekey.xyz/logical-name: assets } }"}, 0, "already belongs to service web"},
		"its own, from the last time": {map[string]string{"claims/b.yaml": bucket}, tree{dir + "api/claims/x.yaml": "kind: Bucket\nmetadata: { labels: { stonekey.xyz/logical-name: assets } }"}, 1, ""},
	}
	for name, tt := range tests {
		t.Run(name, func(t *testing.T) {
			r, c := at(t, "kind-acc", tt.files)
			r.old = tt.old
			got, err := r.claims(c)
			fails(t, err, tt.err)
			if err != nil {
				return
			}
			if len(got) != tt.want {
				t.Fatalf("claims() = %+v, want %d files", got, tt.want)
			}
			for _, f := range got {
				m := f.docs[0].Metadata
				if m.Name != "kind-acc--assets" || m.Namespace != "team--shop" || m.Annotations["steer"] != "" || len(f.docs[0].Spec) != 0 {
					t.Errorf("the tenant's own metadata got through: %+v", f.docs[0])
				}
			}
		})
	}
}

// A link could copy any file the platform can read.
func TestClaimsRefuseLinks(t *testing.T) {
	for _, name := range []string{"claims", "claims/b.yaml"} {
		r, c := at(t, "kind-acc", map[string]string{"values.yaml": ""})
		link := filepath.Join(r.ServiceDir, name)
		if err := os.MkdirAll(filepath.Dir(link), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(t.TempDir(), link); err != nil {
			t.Fatal(err)
		}
		_, err := r.claims(c)
		fails(t, err, "must be a regular")
	}
}

func TestBucketID(t *testing.T) {
	tests := map[string]struct{ namespace, claim, want string }{
		"plain":            {"team--a", "assets", "team-a-assets"},
		"dots":             {"team--a", "my.assets", "team-a-my-assets"},
		"reserved word":    {"google--a", "x", "ggl-a-x"},
		"reserved prefix":  {"goog--a", "x", "sk-goog-a-x"},
		"cut, and no dash": {strings.Repeat("a", 53) + "--b", "x", strings.Repeat("a", 53)},
	}
	for name, tt := range tests {
		t.Run(name, func(t *testing.T) {
			got := BucketID("eks", "production", "us-east", tt.namespace, tt.claim)
			if base := got[:max(0, len(got)-9)]; base != tt.want || len(got) > 63 {
				t.Errorf("BucketID() = %s, want %s and a hash", got, tt.want)
			}
		})
	}
	if BucketID("eks", "production", "us-east", "a--b", "x") == BucketID("gke", "production", "us-east", "a--b", "x") {
		t.Error("two providers share a bucket's name")
	}
}

// A bucket that exists keeps its name, even if we would now call it something else.
func TestStoredBuckets(t *testing.T) {
	r, c := at(t, "kind-acc", map[string]string{"claims/b.yaml": bucket})
	claims, err := r.claims(c)
	fails(t, err, "")
	dir := "clusters/kind/acceptance/eu-central/_buckets/"
	fails(t, r.storedBuckets(c, claims), "")
	if want := dir + BucketID("kind", "acceptance", "eu-central", "team--shop", "assets") + ".yaml"; !slices.Equal(r.out.paths(), []string{want}) {
		t.Errorf("storedBuckets() wrote %v, want %s", r.out.paths(), want)
	}
	r.out, r.old = tree{}, tree{dir + "first-name.yaml": "# Bucket assets of team--shop/api\n", dir + "a.yaml": "# Bucket assets of team--other/api\n"}
	fails(t, r.storedBuckets(c, claims), "")
	if !slices.Equal(r.out.paths(), []string{dir + "first-name.yaml"}) {
		t.Errorf("storedBuckets() wrote %v, want the name it had", r.out.paths())
	}
}

func TestRanges(t *testing.T) {
	tests := map[string]struct {
		cidr string
		port any
		ok   bool
	}{
		"public":             {"203.0.113.0/24", 443, true},
		"private":            {"10.1.0.0/16", 443, false},
		"covers private":     {"0.0.0.0/0", 443, false},
		"the cloud metadata": {"169.254.169.254/32", 80, false},
		"IPv6":               {"2001:db8::/32", 443, false},
		"no port":            {"203.0.113.0/24", nil, false},
		"port too high":      {"203.0.113.0/24", 65536, false},
	}
	for name, tt := range tests {
		t.Run(name, func(t *testing.T) {
			_, err := ranges([]any{object{"cidr": tt.cidr, "port": tt.port}})
			if (err == nil) != tt.ok {
				t.Errorf("ranges(%s, %v) = %v, want ok %v", tt.cidr, tt.port, err, tt.ok)
			}
		})
	}
}

func TestNetworkRules(t *testing.T) {
	const file = "clusters/kind/acceptance/eu-central/kind-acc/_cluster/tenants/team--shop/api.yaml"
	tests := map[string]struct {
		values string
		want   []string // none means no file
		err    string
	}{
		"nothing listed":  {"", nil, ""},
		"another tenant":  {"network: { allowFrom: [Other/App], allowTo: { tenants: [other/db] } }", []string{"metadata.name: other--app", "metadata.name: other--db"}, ""},
		"a public name":   {"network: { allowTo: { hosts: [API.example.com] } }", []string{"matchName: api.example.com", "egressDeny", "169.254.0.0/16"}, ""},
		"a wildcard":      {`network: { allowTo: { hosts: ["*.example.com"] } }`, nil, "exact public name"},
		"a name in here":  {"network: { allowTo: { hosts: [openbao.svc.cluster.local] } }", nil, "exact public name"},
		"not a tenant":    {`network: { allowFrom: ["a/b } }"] }`, nil, "must be <org>/<repo>"},
		"a private range": {"network: { allowTo: { ranges: [{ cidr: 10.0.0.0/8, port: 443 }] } }", nil, "private or reserved"},
	}
	for name, tt := range tests {
		t.Run(name, func(t *testing.T) {
			r, c := at(t, "kind-acc", map[string]string{"values.yaml": tt.values})
			fails(t, r.networkRules(c, r.valueFiles("."), nil), tt.err)
			if _, ok := r.out[file]; ok != (tt.want != nil) {
				t.Fatalf("networkRules() wrote %v", r.out.paths())
			}
			for _, want := range tt.want {
				if !strings.Contains(r.out[file], want) {
					t.Errorf("no %s in:\n%s", want, r.out[file])
				}
			}
			parses(t, r.out)
		})
	}
}

// parses checks that every file is YAML, each document with a kind and a name, in the tenant's namespace if in any.
func parses(t *testing.T, out tree) {
	t.Helper()
	for p, text := range out {
		docs, err := decodeAll[claim](text)
		if err != nil {
			t.Errorf("%s: %v\n%s", p, err, text)
		}
		for _, d := range docs {
			if d.Kind == "" || d.Metadata.Name == "" || !slices.Contains([]string{"", "team--shop", "argocd"}, d.Metadata.Namespace) {
				t.Errorf("%s: %+v", p, d)
			}
		}
	}
}

func TestClusterTenancy(t *testing.T) {
	tests := map[string]struct {
		cluster, laptop string
		want, not       []string
	}{
		"a laptop, with its key":     {"kind-acc", "-----BEGIN\nkey", []string{"[Deny]", "attestors.laptop, ", "            key\n"}, []string{"spread"}},
		"a laptop, without":          {"kind-acc", "", []string{"[Deny]", `githubWorkflowRepository: "Team/Shop"`}, []string{"laptop", "allowInsecureRegistry"}},
		"production never trusts it": {"eks-prod", "key", []string{"[Deny]", "spread: required"}, []string{"laptop", "allowInsecureRegistry"}},
		"elsewhere, only reported":   {"eks-beta-eu", "key", []string{"[Audit]", "unsigned-images: reported"}, []string{"laptop"}},
	}
	for name, tt := range tests {
		t.Run(name, func(t *testing.T) {
			r, c := at(t, tt.cluster, map[string]string{"values.yaml": ""})
			r.laptop = tt.laptop
			fails(t, r.clusterTenancy(c, quota{"8", "16Gi", "50"}), "")
			text := r.out[c.dir()+"/_cluster/tenants/team--shop/_tenant.yaml"]
			for _, want := range append(tt.want, `requests.cpu: "8", requests.memory: 16Gi, pods: "50"`, "enforce: restricted", "backendtrafficpolicies") {
				if !strings.Contains(text, want) {
					t.Errorf("no %q in:\n%s", want, text)
				}
			}
			for _, not := range tt.not {
				if strings.Contains(text, not) {
					t.Errorf("%q in:\n%s", not, text)
				}
			}
			parses(t, r.out)
		})
	}
}

func TestNewOwners(t *testing.T) {
	got := newOwners([]string{"@bo", "@org/team", "amy@example.com", "@amy", "@bo", `@bad"name`, "@x/y/z", "@"})
	if want := (owners{People: []string{"amy", "bo"}, Teams: []string{"org:team"}}); !reflect.DeepEqual(got, want) {
		t.Errorf("newOwners() = %+v, want %+v", got, want)
	}
}

func TestHubTenancy(t *testing.T) {
	r, c := at(t, "kind-acc", map[string]string{"values.yaml": "", "../../CODEOWNERS": "* @amy @org/team someone@example.com\n/.stonekey/api/ @bo # only this\n/.stonekey/ @eve\n"})
	fails(t, r.hubTenancy([]target{c, c}), "")
	dir := "clusters/_hub/hub/tenants/team--shop/"
	if want := []string{dir + "_tenant.yaml", dir + "api/_owners.yaml"}; !slices.Equal(r.out.paths(), want) {
		t.Fatalf("hubTenancy() wrote %v, want %v", r.out.paths(), want)
	}
	tenant, own := r.out[dir+"_tenant.yaml"], r.out[dir+"api/_owners.yaml"]
	for _, want := range []string{`viewers: "amy,bo,eve,org:team"`, `groups: ["amy","org:team"]`, "sourceRepos: [https://git.example.com/gitops]", "name: kind-acc,", `repository-id: "7"`, "kind: Bucket", "kind: HTTPRoute", "kind: BackendTrafficPolicy"} {
		if !strings.Contains(tenant, want) {
			t.Errorf("no %s in:\n%s", want, tenant)
		}
	}
	if strings.Contains(tenant, "eks-prod") {
		t.Errorf("another hub's cluster is in:\n%s", tenant)
	}
	if !strings.Contains(own, `preferred_username: "bo"`) || !strings.Contains(own, "secret/data/team--shop/api/*") || strings.Contains(own, "eve") || strings.Contains(own, "amy") {
		t.Errorf("only bo may enter this service's secrets:\n%s", own)
	}
	if m := repositoryID.FindStringSubmatch(tenant); m == nil || m[1] != "7" {
		t.Errorf("the next render can't find the repository's ID in:\n%s", tenant)
	}
	parses(t, r.out)
}

// GitHub reads the first one it finds, in this order.
func TestReadOwners(t *testing.T) {
	repo := t.TempDir()
	for _, in := range []string{"docs", "", ".github"} {
		if err := writeFile(filepath.Join(repo, in, "CODEOWNERS"), "* @old\n* @from-"+strings.TrimPrefix(in, ".")+"\n"); err != nil {
			t.Fatal(err)
		}
		got, err := readOwners(repo)
		if want := "from-" + strings.TrimPrefix(in, "."); err != nil || !slices.Equal(got.of("*").People, []string{want}) {
			t.Errorf("readOwners() = %v, %v, want %s", got, err, want)
		}
	}
	if got, err := readOwners(t.TempDir()); err != nil || len(got.everyone().All()) != 0 {
		t.Errorf("readOwners() without the file = %v, %v", got, err)
	}
}

func TestCloudRole(t *testing.T) {
	files := map[string]string{"values.yaml": "", "claims/b.yaml": bucket}
	for name, want := range map[string]int{"kind-dev": 1, "eks-prod": 2, "kind-acc": 0} { // the last one has no AWS storage
		r, c := at(t, name, files)
		claims, err := r.claims(c)
		fails(t, err, "")
		fails(t, r.cloudRole(c, claims), "")
		text := r.out["clusters/_hub/"+c.Hub+"/tenants/team--shop/api/"+c.Env+"/"+name+".yaml"]
		if got := strings.Count(text, "\nkind: "); got != want {
			t.Errorf("cloudRole() on %s has %d objects, want %d:\n%s", name, got, want, text)
		}
		parses(t, r.out)
		r.out = tree{}
		if fails(t, r.cloudRole(c, nil), ""); len(r.out) != 0 {
			t.Errorf("cloudRole() on %s without a bucket wrote %v", name, r.out.paths())
		}
	}
}
