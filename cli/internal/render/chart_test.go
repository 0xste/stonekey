package render

import (
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// at returns the renderer with its service placed on one of the test clusters.
func at(t *testing.T, name string, files map[string]string) (*renderer, target) {
	t.Helper()
	r := testRenderer(t, files)
	r.TargetsDir, r.work, r.charts, r.out, r.commit = filepath.Join(r.Root, "platform", "targets"), t.TempDir(), map[string]string{}, tree{}, "abc1234"
	r.Version = "v9"
	r.service = &service{name: "api", repository: "team/shop", namespace: "team--shop", source: "Team/Shop", id: "7"}
	p, err := r.place()
	if err != nil {
		t.Fatal(err)
	}
	i := slices.IndexFunc(p.targets, func(c target) bool { return c.Name == name })
	if i < 0 {
		t.Fatalf("not placed on %s", name)
	}
	return r, p.targets[i]
}

func TestPickChart(t *testing.T) {
	// A checkout whose chart is at 0.3.0, with two tags of 0.2 and one of 0.1.
	root := t.TempDir()
	run := func(args ...string) {
		t.Helper()
		args = append([]string{"-C", root, "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false"}, args...)
		if out, err := exec.Command("git", args...).CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v\n%s", args, err, out)
		}
	}
	run("init", "-q")
	for _, v := range []string{"0.1.0", "0.2.9", "0.2.10", "0.3.0"} {
		if err := writeFile(filepath.Join(root, "charts", "workload", "Chart.yaml"), "version: "+v+"\n"); err != nil {
			t.Fatal(err)
		}
		run("add", "-A")
		run("commit", "-qm", v)
		run("tag", "workload-v"+v)
	}
	tests := map[string]struct{ base, overlay, version, source, err string }{
		"none asked for":            {"", "", "0.3.0", "charts/workload", ""},
		"the current one":           {`chart: { name: workload, version: "0.3" }`, "", "0.3.0", "charts/workload", ""},
		"the one before, newest":    {`chart: { version: "0.2" }`, "", "0.2.10", "tag workload-v0.2.10", ""},
		"another in an overlay":     {`chart: { version: "0.2" }`, `chart: { version: "0.3" }`, "0.3.0", "charts/workload", ""},
		"too old":                   {`chart: { version: "0.1" }`, "", "", "", `isn't supported. Use "0.3", or "0.2" for now`},
		"not approved":              {"chart: { name: mine }", "", "", "", "isn't approved. Use one of: workload"},
		"a path in place of a name": {"chart: { name: ../charts/workload }", "", "", "", "isn't approved"},
		"not a map":                 {"chart: workload", "", "", "", "chart must be"},
	}
	for name, tt := range tests {
		t.Run(name, func(t *testing.T) {
			r, c := at(t, "kind-acc", map[string]string{"values.yaml": tt.base, "acceptance/values.yaml": tt.overlay})
			r.Root = root
			got, err := r.pickChart(t.Context(), c)
			fails(t, err, tt.err)
			if err == nil && (got.version != tt.version || got.source != tt.source) {
				t.Errorf("pickChart() = %+v, want %s from %s", got, tt.version, tt.source)
			}
		})
	}
}

// With Helm and the platform's real chart.
func TestTemplate(t *testing.T) {
	r, c := at(t, "kind-acc", map[string]string{
		"values.yaml":            "image: { name: api, tag: x }\nreplicaCount: 2\nglobal: { region: somewhere-else }\nfullnameOverride: somebody-else",
		"acceptance/values.yaml": "replicaCount: 3",
	})
	chart, err := r.pickChart(t.Context(), c)
	fails(t, err, "")
	layers, err := r.layers(c)
	fails(t, err, "")
	identity, err := r.identity(c, chart, nil)
	fails(t, err, "")
	out, err := r.template(t.Context(), c, chart, append(slices.Clone(layers), identity))
	if err != nil {
		t.Fatal(err)
	}
	docs, err := workloadDocs(out)
	fails(t, err, "")
	i := slices.IndexFunc(docs, func(d workloadDoc) bool { return d.Kind == "Deployment" })
	if i < 0 || docs[i].Metadata.Name != "api" || docs[i].Spec.Replicas == nil || *docs[i].Spec.Replicas != 3 {
		t.Errorf("want Deployment api with the overlay's 3 copies, got:\n%s", out)
	}
	if strings.Contains(out, "somebody-else") || strings.Contains(out, "somewhere-else") || !strings.Contains(out, "ghcr.io/") {
		t.Errorf("the platform's own values have to win, got:\n%s", out)
	}

	info, err := r.info(c, chart, layers)
	fails(t, err, "")
	for _, want := range []string{`repository: "team/shop"`, `name: "kind-acc"`, `commit: "abc1234"`, `cli: "v9"`, `- ".stonekey/api/acceptance/values.yaml"`, `- "platform/targets/local.yaml"`} {
		if !strings.Contains(info, want) {
			t.Errorf("info() has no %s:\n%s", want, info)
		}
	}
}

func TestRegistry(t *testing.T) {
	for name, tt := range map[string]struct{ cluster, laptop, want string }{
		"a laptop cluster, on GitHub":        {"kind-acc", "", "ghcr.io/0xste"},
		"a laptop cluster, with its own key": {"kind-acc", "key", ""},
		"a real cluster":                     {"eks-prod", "", ""},
	} {
		t.Run(name, func(t *testing.T) {
			r, c := at(t, tt.cluster, map[string]string{"values.yaml": ""})
			r.laptop, r.platform.repository = tt.laptop, "0xSte/stonekey"
			chart, err := r.pickChart(t.Context(), c)
			fails(t, err, "")
			want := tt.want
			if want == "" {
				v, err := mergeFiles([]string{filepath.Join(chart.dir, "values.yaml"), filepath.Join(r.TargetsDir, c.Target+".yaml")})
				fails(t, err, "")
				want = text(child(v, "global")["imageRegistry"])
			}
			if got, err := r.registry(c, chart); err != nil || got != want {
				t.Errorf("registry() = %q, %v, want %q", got, err, want)
			}
		})
	}
}

func TestAsks(t *testing.T) {
	const deployment = `
kind: Deployment
metadata: { name: api }
spec:
  replicas: 2
  template: { spec: { containers: [{ resources: { requests: { cpu: 500m, memory: 1Gi } } }, { resources: { requests: { cpu: 1 } } }] } }
`
	tests := map[string]struct {
		workload string
		updating bool
		want     demand
	}{
		"running":                       {deployment, false, demand{pods: 2, cpu: 3, memory: 2 << 30}},
		"one more while it is updated":  {deployment, true, demand{pods: 3, cpu: 4.5, memory: 3 << 30}},
		"as many as it can grow to":     {deployment + "---\nkind: HorizontalPodAutoscaler\nspec: { maxReplicas: 4 }\n", true, demand{pods: 5, cpu: 7.5, memory: 5 << 30}},
		"other kinds are not copies":    {"kind: Service\n---\n" + deployment + "---\n# empty\n", false, demand{pods: 2, cpu: 3, memory: 2 << 30}},
		"a broken file":                 {"old\n", false, demand{}},
		"nothing that runs":             {"kind: Service\n", true, demand{}},
		"a fixed number of extra ones":  {strings.Replace(deployment, "replicas: 2", "replicas: 2\n  strategy: { rollingUpdate: { maxSurge: 2 } }", 1), true, demand{pods: 4, cpu: 6, memory: 4 << 30}},
		"none extra":                    {strings.Replace(deployment, "replicas: 2", "replicas: 2\n  strategy: { rollingUpdate: { maxSurge: 0 } }", 1), true, demand{pods: 2, cpu: 3, memory: 2 << 30}},
		"switched off by zero replicas": {strings.Replace(deployment, "replicas: 2", "replicas: 0", 1), true, demand{}},
	}
	for name, tt := range tests {
		t.Run(name, func(t *testing.T) {
			got, err := asks(tt.workload, tt.updating)
			if err != nil || got != tt.want {
				t.Errorf("asks() = %+v, %v, want %+v", got, err, tt.want)
			}
		})
	}
	if _, err := asks(strings.Replace(deployment, "500m", "lots", 1), false); err == nil {
		t.Error("asks() took a CPU request of lots")
	}
}

// An autoscaled service counts once, for as many copies as it can grow to.
func TestCheckQuota(t *testing.T) {
	workload := func(copies, cpu string) string {
		return "kind: Deployment\nspec: { replicas: " + copies + ", strategy: { rollingUpdate: { maxSurge: 0 } }, template: { spec: { containers: [{ resources: { requests: { cpu: " + cpu + ", memory: 1Gi } } }] } } }\n"
	}
	const scaled = "---\nkind: HorizontalPodAutoscaler\nspec: { maxReplicas: 30 }\n"
	dir := "clusters/kind/acceptance/eu-central/kind-acc/team/"
	tests := map[string]struct {
		workload string
		old      tree
		own      map[string]string
		err      string
	}{
		"exactly all of it":       {workload("16", "500m"), nil, nil, ""},
		"too much of both":        {workload("17", "500m"), nil, nil, "8.5 CPUs, and may have 8, 17.0Gi of memory, and may have 16Gi"},
		"autoscaled, 30 pods":     {workload("1", "10m") + scaled, nil, map[string]string{"pods": "30", "memory": "64Gi", "reason": "x"}, ""},
		"another service counts":  {workload("10", "100m"), tree{dir + "shop/web/workload.yaml": workload("7", "100m")}, nil, "17.0Gi of memory"},
		"its own old one doesn't": {workload("10", "100m"), tree{dir + "shop/api/workload.yaml": workload("7", "100m")}, nil, ""},
		"nor another tenant's":    {workload("10", "100m"), tree{dir + "other/web/workload.yaml": workload("7", "100m")}, nil, ""},
		"more, with a reason":     {workload("17", "500m"), nil, map[string]string{"cpu": "9", "memory": "20Gi", "reason": "a sale"}, ""},
		"more, without":           {workload("1", "1"), nil, map[string]string{"cpu": "9"}, "needs a reason"},
		"more, but unreadable":    {workload("1", "1"), nil, map[string]string{"cpu": "lots", "reason": "x"}, "whole numbers"},
		"an unreadable request":   {workload("1", "lots"), nil, nil, "can't read what api requests"},
	}
	for name, tt := range tests {
		t.Run(name, func(t *testing.T) {
			r, c := at(t, "kind-acc", map[string]string{"values.yaml": ""})
			r.old = tt.old
			r.platform.quotas = quotas{
				Environments: map[string]map[string]string{"acceptance": {"cpu": "8", "memory": "16Gi", "pods": "50"}},
				Tenants:      map[string]map[string]map[string]string{"team/shop": {"acceptance": tt.own}},
			}
			_, err := r.checkQuota(c, tt.workload)
			fails(t, err, tt.err)
		})
	}
}

func TestCheckSelectors(t *testing.T) {
	deployment := func(label string) string {
		return "kind: Deployment\nmetadata: { name: api }\nspec: { selector: { matchLabels: { app: " + label + " } } }\n"
	}
	r := &renderer{}
	fails(t, r.checkSelectors(target{}, deployment("a"), deployment("a")), "")
	fails(t, r.checkSelectors(target{}, "", deployment("a")), "")
	fails(t, r.checkSelectors(target{}, deployment("a"), deployment("b")), "changes the selector of Deployment api")
}

func TestLayersNeedATarget(t *testing.T) {
	r, c := at(t, "kind-acc", map[string]string{"values.yaml": ""})
	if _, err := os.Stat(filepath.Join(r.TargetsDir, c.Target+".yaml")); err != nil {
		t.Fatal(err)
	}
	c.Target = "azure"
	_, err := r.layers(c)
	fails(t, err, "target 'azure'")
}
