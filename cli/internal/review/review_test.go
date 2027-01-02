package review

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"stonekey.xyz/cli/internal/render"
)

const workload = `apiVersion: apps/v1
kind: Deployment
metadata: { name: api, namespace: org--repo, labels: { app.kubernetes.io/version: "1" } }
spec:
  replicas: 3
  strategy: { rollingUpdate: { maxUnavailable: 0 } }
  template:
    spec:
      containers:
        - name: api
          image: example/api@sha256:1
          env: [{ name: A, value: "1" }, { name: B, value: "2" }]
          resources: { limits: { memory: 256Mi } }
---
`

const (
	prod   = "clusters/eks/production/us-east/eks-us/"
	other  = "clusters/gke/production/eu-central/gke-eu/"
	deploy = "org/repo/api/workload.yaml"
)

func folder(t *testing.T, files map[string]string) string {
	t.Helper()
	dir := t.TempDir()
	for name, text := range files {
		file := filepath.Join(dir, name)
		if err := os.MkdirAll(filepath.Dir(file), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(file, []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	return dir
}

func TestCompare(t *testing.T) {
	namespace := "apiVersion: v1\nkind: Namespace\nmetadata: { name: org--repo, labels: { pod-security.kubernetes.io/enforce: restricted } }\n"
	bucket := "apiVersion: platform.stonekey.xyz/v1alpha1\nkind: StoredBucket\nmetadata: { name: eks--org--repo--assets }\n"
	claim := "apiVersion: platform.stonekey.xyz/v1alpha1\nkind: Bucket\nmetadata: { name: assets, namespace: org--repo }\n"
	database := "apiVersion: platform.stonekey.xyz/v1alpha1\nkind: StoredPostgres\nmetadata: { name: org-repo-orders }\n"
	before := map[string]string{
		prod + deploy: workload, other + deploy: workload,
		prod + "_cluster/tenants/org--repo/_tenant.yaml":   namespace,
		prod + "org/repo/api/claims/bucket.yaml":           claim,
		"clusters/eks/production/us-east/_buckets/a.yaml":  bucket,
		"clusters/_hub/hub/tenants/org--repo/_tenant.yaml": namespace,
		prod + "_databases/a.yaml":                         database,
	}
	tests := map[string]struct {
		file, old, new string // new is empty: the file goes
		risk, want     string // in the row
	}{
		"more copies":                {prod + deploy, "replicas: 3", "replicas: 4", "Low", "copies: `3` → `4`"},
		"down to two":                {prod + deploy, "replicas: 3", "replicas: 2", "Low", "copies: `3` → `2`"},
		"one copy":                   {prod + deploy, "replicas: 3", "replicas: 1", "**High**", "copies: `3` → `1`"},
		"far fewer":                  {prod + deploy, "replicas: 3", "replicas: 0", "**High**", "copies: `3` → `0`"},
		"copies that aren't said":    {prod + deploy, "replicas: 3", "paused: true", "**High**", "copies: `3` → nothing"},
		"more memory":                {prod + deploy, "256Mi", "1Gi", "Low", "memory limit: `256Mi` → `1Gi`"},
		"less memory":                {prod + deploy, "256Mi", "128Mi", "**High**", "⚠️ memory limit: `256Mi` → `128Mi`<br>pods restart"},
		"no memory limit":            {prod + deploy, "{ memory: 256Mi }", "{}", "**High**", "memory limit: `256Mi` → nothing"},
		"another image":              {prod + deploy, "sha256:1", "sha256:2", "Low", "image: `example/api@sha256:1` → `example/api@sha256:2`<br>pods restart, a new one before each old one goes"},
		"one more variable":          {prod + deploy, "env: [", "env: [{ name: NEW, value: x }, ", "Low", "| variable NEW"},
		"variables in another order": {prod + deploy, `{ name: A, value: "1" }, { name: B, value: "2" }`, `{ name: B, value: "2" }, { name: A, value: "1" }`, "Low", "| pods restart"},
		"text that breaks a table":   {prod + deploy, `value: "1"`, `value: "a|b` + "`" + `\nc"`, "Low", "`1` → `a\\|b' c`"},
		"what no rule knows":         {prod + deploy, "      containers:", "      hostNetwork: true\n      containers:", "**High**", "Deployment: `hostNetwork` changes"},
		"a namespace's security":     {prod + "_cluster/tenants/org--repo/_tenant.yaml", "restricted", "privileged", "**High**", "pod-security.kubernetes.io/enforce` changes"},
		"a stored bucket goes":       {"clusters/eks/production/us-east/_buckets/a.yaml", "", "", "**High**", "| eks in us-east | StoredBucket `assets` is removed, **but only if it is empty** |"},
		"a bucket nobody claims":     {"clusters/eks/production/us-east/_buckets/a.yaml", "--assets }", "--assets, annotations: { stonekey.xyz/unclaimed: \"true\" } }", "**High**", "| bucket without a claim: nothing → `true` |"},
		"a database nobody claims":   {prod + "_databases/a.yaml", "-orders }", "-orders, annotations: { stonekey.xyz/unclaimed: \"true\" } }", "**High**", "| database without a claim: nothing → `true` |"},
		"a claim goes":               {prod + "org/repo/api/claims/bucket.yaml", "", "", "**High**", "| Bucket `assets` is removed |"},
		"a new object":               {prod + deploy, "---\n", "---\napiVersion: v1\nkind: ConfigMap\nmetadata: { name: c }\n", "Low", "new ConfigMap `c`"},
	}
	for name, tt := range tests {
		t.Run(name, func(t *testing.T) {
			a, b := folder(t, before), folder(t, before)
			file := filepath.Join(b, tt.file)
			if tt.new == "" {
				if err := os.Remove(file); err != nil {
					t.Fatal(err)
				}
			} else {
				changed := strings.Replace(before[tt.file], tt.old, tt.new, 1)
				if changed == before[tt.file] {
					t.Fatal("the test changes nothing")
				}
				if err := os.WriteFile(file, []byte(changed), 0o644); err != nil {
					t.Fatal(err)
				}
			}
			got, err := compare(a, b, "")
			if err != nil {
				t.Fatal(err)
			}
			head := map[string]string{"Low": "safe to merge", "**High**": "look before you merge"}[tt.risk]
			var rows []string
			for l := range strings.Lines(got) {
				if strings.HasPrefix(l, "| Production |") {
					rows = append(rows, l)
				}
			}
			if len(rows) != 1 || !strings.Contains(rows[0], tt.want) || !strings.HasSuffix(rows[0], "| "+tt.risk+" |\n") || !strings.Contains(got, head) {
				t.Errorf("want %q, risk %s, in:\n%s", tt.want, tt.risk, got)
			}
		})
	}
}

func TestCompareRows(t *testing.T) {
	same := map[string]string{prod + deploy: workload, other + deploy: workload}
	more := map[string]string{}
	for f, text := range same {
		more[f] = strings.Replace(text, "replicas: 3", "replicas: 4", 1)
	}
	version := map[string]string{prod + deploy: strings.Replace(workload, `version: "1"`, `version: "2"`, 1), other + deploy: workload}
	tests := map[string]struct {
		a, b    map[string]string
		warning string
		want    string // all of it, or the part after the "…"
	}{
		"nothing":                            {same, same, "", "**Stonekey: nothing changes** ✅"},
		"nothing, and a warning":             {same, same, "soon", "**Stonekey: nothing changes** ⚠️\n\nsoon"},
		"a version label":                    {same, version, "", "**Stonekey: nothing changes** ✅"},
		"a warning makes it worth a look":    {same, more, "soon", "…look before you merge** ⚠️\n\nsoon\n"},
		"the same on two clusters, one row":  {same, more, "", "…| Production | eks-us, gke-eu | copies: `3` → `4` | Low |\n\n"},
		"the same on two clusters, one diff": {same, more, "", "…# production: eks-us, production: gke-eu\n  Deployment `api`.spec.replicas: 3 -> 4\n~~~~"},
		"a new service":                      {nil, same, "", "…| new Deployment `api` | **High** |"},
	}
	for name, tt := range tests {
		t.Run(name, func(t *testing.T) {
			got, err := compare(folder(t, tt.a), folder(t, tt.b), tt.warning)
			if err != nil {
				t.Fatal(err)
			}
			if part, ok := strings.CutPrefix(tt.want, "…"); ok && !strings.Contains(got, part) || !ok && got != tt.want {
				t.Errorf("compare() = %s\nwant %s", got, tt.want)
			}
		})
	}
}

// A path the renderer doesn't write would be a change that nobody sees.
func TestCompareOddPath(t *testing.T) {
	if _, err := compare(folder(t, nil), folder(t, map[string]string{"clusters/eks/a.yaml": "kind: A"}), ""); err == nil {
		t.Error("compare() took a file it can't place")
	}
}

func TestCustom(t *testing.T) {
	dir := folder(t, map[string]string{"a.yaml": `
{ apiVersion: v1, kind: Service }
---
{ apiVersion: apps/v1, kind: Deployment }
---
{ apiVersion: networking.k8s.io/v1, kind: NetworkPolicy }
---
{ apiVersion: gateway.networking.k8s.io/v1, kind: HTTPRoute }
---
{ apiVersion: platform.stonekey.xyz/v1alpha1, kind: Bucket }
`})
	got, err := custom([]string{filepath.Join(dir, "a.yaml")})
	if want := "gateway.networking.k8s.io/v1/HTTPRoute platform.stonekey.xyz/v1alpha1/Bucket"; err != nil || strings.Join(got, " ") != want {
		t.Errorf("custom() = %v, %v, want %s", got, err, want)
	}
}

func TestReadVersions(t *testing.T) {
	tests := map[string]struct{ about, clusters, want, err string }{
		"both, and a cluster's own": {"kubernetes: 1.35.8\nnextKubernetes: 1.36.8", "clusters: [{ cluster: a }, { cluster: b, kubernetes: 1.34.1 }]", "1.35.8 1.36.8 1.34.1", ""},
		"no next one":               {"kubernetes: 1.35.8", "clusters: []", "", "exact versions"},
		"not exact":                 {"kubernetes: 1.35.8\nnextKubernetes: 1.36.8", `clusters: [{ cluster: b, kubernetes: "1.34" }]`, "", "not '1.34'"},
	}
	for name, tt := range tests {
		t.Run(name, func(t *testing.T) {
			dir := folder(t, map[string]string{"platform/inventory/platform.yaml": tt.about, "clusters.yaml": tt.clusters})
			v, err := readVersions(render.Options{Root: dir, Inventory: filepath.Join(dir, "clusters.yaml")})
			if tt.err != "" {
				if err == nil || !strings.Contains(err.Error(), tt.err) {
					t.Errorf("readVersions() = %v, want %q", err, tt.err)
				}
				return
			}
			if got := strings.TrimSpace(v.runs + " " + v.next + " " + v.own["b"]); err != nil || got != tt.want {
				t.Errorf("readVersions() = %s, %v, want %s", got, err, tt.want)
			}
		})
	}
}

// Through a symlink too, as /tmp is one on a Mac.
func TestAt(t *testing.T) {
	dir := folder(t, map[string]string{"repo/tenant/.stonekey/api/values.yaml": "", "outside/values.yaml": ""})
	link := filepath.Join(dir, "link")
	if err := os.Symlink(filepath.Join(dir, "repo"), link); err != nil {
		t.Fatal(err)
	}
	o := render.Options{Root: link, ServiceDir: filepath.Join(dir, "repo/tenant/.stonekey/api"), Inventory: filepath.Join(link, "clusters.yaml"), Regions: "/else/regions.yaml"}
	got, err := at(o, "/base")
	if err != nil || got.ServiceDir != "/base/tenant/.stonekey/api" || got.Inventory != "/base/clusters.yaml" || got.Regions != "/else/regions.yaml" || got.Root != "/base" {
		t.Errorf("at() = %+v, %v", got, err)
	}
	o.ServiceDir = filepath.Join(dir, "outside")
	if _, err := at(o, "/base"); err == nil {
		t.Error("at() took a service outside the checkout")
	}
}
