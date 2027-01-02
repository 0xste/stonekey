package render

import (
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

const (
	orders  = "apiVersion: platform.stonekey.xyz/v1alpha1\nkind: Postgres\nmetadata: { name: orders }\nspec: { majorVersion: \"18\" }\n"
	ordered = acceptance + "_databases/"
	kept    = "# Postgres orders of team--shop/web\nkind: StoredPostgres\nmetadata: { name: x }\nspec: { cluster: kind-acc, tenant: team--shop, name: orders, cpu: 100m, memory: 512Mi, diskSize: 20Gi }\n"
)

// withPostgres gives the renderer a platform that has this kind of claim, whatever the real one has.
func withPostgres(t *testing.T, r *renderer) {
	t.Helper()
	root := t.TempDir()
	link := func(dir string) {
		entries, err := os.ReadDir(filepath.Join(r.Root, dir))
		if err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(filepath.Join(root, dir), 0o755); err != nil {
			t.Fatal(err)
		}
		for _, e := range entries {
			if p := filepath.Join(dir, e.Name()); p != "claims" && p != "claims/postgres" {
				if err := os.Symlink(filepath.Join(r.Root, p), filepath.Join(root, p)); err != nil {
					t.Fatal(err)
				}
			}
		}
	}
	link(".")
	link("claims")
	for name, text := range map[string]string{
		"definition.yaml": `
spec:
  group: platform.stonekey.xyz
  names: { kind: Postgres, plural: postgreses }
  versions:
    - name: v1alpha1
      served: true
      schema:
        openAPIV3Schema:
          properties:
            spec:
              properties:
                majorVersion: { type: string }
                resources:
                  properties: { cpu: { default: 100m }, memory: { default: 512Mi }, diskSize: { default: 10Gi } }
`,
		"form.yaml": "platforms: { kind: {}, rke2: {} }\nnotInProduction: There are no backups yet.\n",
	} {
		if err := writeFile(filepath.Join(root, "claims", "postgres", name), text); err != nil {
			t.Fatal(err)
		}
	}
	r.Root = root
	var err error
	if r.platform, err = loadPlatform(r.Options); err != nil {
		t.Fatal(err)
	}
}

func atPostgres(t *testing.T, files map[string]string) (*renderer, target) {
	t.Helper()
	r, c := at(t, "kind-acc", files)
	withPostgres(t, r)
	r.platform.quotas = quotas{Environments: map[string]map[string]string{"acceptance": {"cpu": "8", "memory": "16Gi", "pods": "50", "disk": "50Gi"}}}
	return r, c
}

// Everything the platform gives a service for its database, apart from what Crossplane makes.
func TestPostgres(t *testing.T) {
	history := strings.Replace(orders, "orders", "history", 1)
	history = strings.Replace(history, `"18"`, `"18", resources: { cpu: 500m, diskSize: 20Gi }`, 1)
	r, c := atPostgres(t, map[string]string{"claims/a.yaml": orders, "claims/b.yaml": history})
	claims, err := r.claims(c)
	fails(t, err, "")
	fails(t, r.stored(c, claims), "")
	for name, want := range map[string]object{
		"orders":  {"cpu": "100m", "memory": "512Mi", "diskSize": "10Gi"},
		"history": {"cpu": "500m", "memory": "512Mi", "diskSize": "20Gi"},
	} {
		id := DatabaseID("kind-acc", "team--shop", name)
		got, err := decodeAll[claim](r.out[ordered+id+".yaml"])
		if err != nil || len(got) != 1 {
			t.Fatalf("%s: %v, %+v in %v", name, err, got, r.out.paths())
		}
		maps.Copy(want, object{"cluster": "kind-acc", "tenant": "team--shop", "name": name, "majorVersion": "18"})
		db := got[0]
		if db.Kind != "StoredPostgres" || db.Metadata.Namespace != "stonekey-postgres" || db.Metadata.Name != id ||
			db.Metadata.Labels[labelCluster] != "kind-acc" || db.Metadata.Labels["stonekey.xyz/tenant"] != "team--shop" || db.Metadata.Labels[labelClaim] != name {
			t.Errorf("%s: %+v", name, db)
		}
		if !maps.Equal(db.Spec, want) {
			t.Errorf("%s: spec %v, want %v", name, db.Spec, want)
		}
	}
	fails(t, r.networkRules(c, r.valueFiles("."), claims), "")
	rules := r.out[acceptance+"_cluster/tenants/team--shop/api.yaml"]
	for _, name := range []string{"orders", "history"} {
		if !strings.Contains(rules, "k8s:io.kubernetes.pod.namespace: team--shop--postgres, cnpg.io/cluster: "+name+" }") {
			t.Errorf("no way to %s:\n%s", name, rules)
		}
	}
	if strings.Count(rules, `port: "5432"`) != 2 {
		t.Errorf("want only Postgres' port:\n%s", rules)
	}
	file, err := r.identity(c, chart{name: "workload", dir: filepath.Join(r.Root, "charts", "workload")}, claims)
	fails(t, err, "")
	values, err := MergeFiles([]string{file})
	fails(t, err, "")
	if got := list(child(values, "podSecurityContext")["supplementalGroups"]); !slices.Equal(got, []string{"0"}) {
		t.Errorf("the service can't read its key, with groups %v", got)
	}
	if got := list(child(values, "global")["secrets"]); !slices.Equal(got, []string{"orders-postgres", "history-postgres"}) {
		t.Errorf("mounted: %v", got)
	}
}

func TestPostgresRefused(t *testing.T) {
	secret := "apiVersion: platform.stonekey.xyz/v1alpha1\nkind: Secret\nmetadata: { name: orders-postgres }\nspec: { keys: [A] }\n"
	named := func(name string) map[string]string {
		return map[string]string{"claims/a.yaml": strings.Replace(orders, "orders", name, 1)}
	}
	tests := map[string]struct {
		files     map[string]string
		old       tree
		namespace string
		err       string
	}{
		"fine":                          {named("orders"), nil, "", ""},
		"a name of 50":                  {named(strings.Repeat("a", 50)), nil, "", ""},
		"a name of 51":                  {named(strings.Repeat("a", 51)), nil, "", "at most 50"},
		"a name with a dot":             {named("my.orders"), nil, "", "small letters, digits and dashes"},
		"a name that starts with one":   {named("1st"), nil, "", "start with a letter"},
		"a namespace of 63":             {named("orders"), nil, "team--" + strings.Repeat("a", 47), ""},
		"a namespace of 64":             {named("orders"), nil, "team--" + strings.Repeat("a", 48), "64 characters (max 63)"},
		"a secret with its folder":      {map[string]string{"claims/a.yaml": orders, "claims/b.yaml": secret}, nil, "", "more than one claim is named: Secret orders-postgres"},
		"another service's secret":      {named("orders"), tree{acceptance + "team/shop/web/claims/x.yaml": "kind: Secret\nmetadata: { labels: { stonekey.xyz/logical-name: orders-postgres } }"}, "", "already belongs to service web"},
		"another service's database":    {named("orders"), tree{acceptance + "team/shop/web/claims/x.yaml": "kind: Postgres\nmetadata: { labels: { stonekey.xyz/logical-name: orders } }"}, "", "Postgres orders already belongs to service web"},
		"smaller than its disk was":     {named("orders"), tree{ordered + DatabaseID("kind-acc", "team--shop", "orders") + ".yaml": kept}, "", "has a disk of 20Gi, and a disk can't shrink to 10Gi"},
		"the same disk, claimed again":  {map[string]string{"claims/a.yaml": strings.Replace(orders, `"18"`, `"18", resources: { diskSize: 20Gi }`, 1)}, tree{ordered + DatabaseID("kind-acc", "team--shop", "orders") + ".yaml": kept}, "", ""},
		"a size that can't be read":     {map[string]string{"claims/a.yaml": strings.Replace(orders, `"18"`, `"18", resources: { diskSize: lots }`, 1)}, tree{ordered + DatabaseID("kind-acc", "team--shop", "orders") + ".yaml": kept}, "", "claim orders: resources.diskSize: cannot read lots"},
		"a database of the same name":   {named("orders"), tree{"clusters/kind/development/eu-west/kind-dev/_databases/x.yaml": kept}, "", ""},
		"another claim, a smaller disk": {named("history"), tree{ordered + DatabaseID("kind-acc", "team--shop", "orders") + ".yaml": kept}, "", ""},
	}
	for name, tt := range tests {
		t.Run(name, func(t *testing.T) {
			r, c := atPostgres(t, tt.files)
			r.old = tt.old
			if tt.namespace != "" {
				r.service.namespace = tt.namespace
			}
			claims, err := r.claims(c)
			if err == nil {
				err = r.stored(c, claims)
			}
			fails(t, err, tt.err)
		})
	}
}

// Production says why, and where the claim may be instead. Another kind of claim is taken there.
func TestNotInProduction(t *testing.T) {
	for file, want := range map[string]string{
		"claims/a.yaml":            "production refuses Postgres: There are no backups yet. Put the claim in the folders of the environments that may have it, such as acceptance/claims/",
		"production/claims/a.yaml": "production refuses Postgres",
		"acceptance/claims/a.yaml": "",
	} {
		r, c := at(t, "kind-us", map[string]string{file: orders, "claims/b.yaml": bucket})
		withPostgres(t, r)
		_, err := r.claims(c)
		fails(t, err, want)
	}
}

func TestNotOnThisCloud(t *testing.T) {
	r, c := at(t, "eks-beta-eu", map[string]string{"claims/a.yaml": orders})
	withPostgres(t, r)
	_, err := r.claims(c)
	fails(t, err, "Postgres isn't offered on eks, where the service runs too. Only on: kind, rke2")
}

// Two clusters, teams or claims never get one database, however long their names are.
func TestDatabaseID(t *testing.T) {
	long := strings.Repeat("a", 50)
	seen := map[string]bool{}
	for _, of := range [][3]string{{"c", "a--b", "x"}, {"d", "a--b", "x"}, {"c", "a--c", "x"}, {"c", "a--b", "y"}, {"c", "t--" + long, long + "1"}, {"c", "t--" + long, long + "2"}} {
		id := DatabaseID(of[0], of[1], of[2])
		if seen[id] || len(id) > 63 {
			t.Errorf("DatabaseID(%v) = %s", of, id)
		}
		seen[id] = true
	}
}

// A database counts with the services, also when nobody claims it, as it still runs.
func TestCheckQuotaDatabases(t *testing.T) {
	const workload = "kind: Deployment\nspec: { replicas: 1, strategy: { rollingUpdate: { maxSurge: 0 } }, template: { spec: { containers: [{ resources: { requests: { cpu: 1, memory: 1Gi } } }] } } }\n"
	db := func(tenant, cpu, memory, disk string) string {
		return "kind: StoredPostgres\nspec: { tenant: " + tenant + ", cpu: " + cpu + ", memory: " + memory + ", diskSize: " + disk + " }\n"
	}
	tests := map[string]struct {
		old, out tree
		err      string
	}{
		"all of it":                 {tree{ordered + "a.yaml": db("team--shop", "7", "15Gi", "50Gi")}, nil, ""},
		"too much CPU":              {tree{ordered + "a.yaml": db("team--shop", "7100m", "1Gi", "1Gi")}, nil, "and its databases (1, claimed or not) can ask for 8.1 CPUs, and may have 8."},
		"too much memory":           {nil, tree{ordered + "a.yaml": db("team--shop", "1", "15Gi", "1Gi"), ordered + "b.yaml": db("team--shop", "1", "1Gi", "1Gi")}, "17.0Gi of memory"},
		"too much disk":             {tree{ordered + "a.yaml": db("team--shop", "1", "1Gi", "30Gi")}, tree{ordered + "b.yaml": db("team--shop", "1", "1Gi", "21Gi")}, "51.0Gi of disk, and may have 50Gi"},
		"the new size counts":       {tree{ordered + "a.yaml": db("team--shop", "1", "1Gi", "30Gi")}, tree{ordered + "a.yaml": db("team--shop", "1", "1Gi", "50Gi")}, ""},
		"not another tenant's":      {tree{ordered + "a.yaml": db("team--other", "9", "1Gi", "90Gi")}, nil, ""},
		"not on another cluster":    {tree{"clusters/kind/development/eu-west/kind-dev/_databases/a.yaml": db("team--shop", "9", "1Gi", "90Gi")}, nil, ""},
		"a size that can't be read": {tree{ordered + "a.yaml": db("team--shop", "1", "lots", "1Gi")}, nil, "can't read what a database asks for"},
	}
	for name, tt := range tests {
		t.Run(name, func(t *testing.T) {
			r, c := atPostgres(t, nil)
			r.old, r.out = tt.old, tt.out
			_, err := r.checkQuota(c, workload)
			fails(t, err, tt.err)
		})
	}
	t.Run("no limit for disks", func(t *testing.T) {
		r, c := atPostgres(t, nil)
		r.old = tree{ordered + "a.yaml": db("team--shop", "1", "1Gi", "1Gi")}
		delete(r.platform.quotas.Environments["acceptance"], "disk")
		_, err := r.checkQuota(c, workload)
		fails(t, err, "1.0Gi of disk, and may have 0Gi")
	})
}

// The claim goes and comes back. The database stays, and only what lets the service in goes.
func TestRunPostgres(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "gitops")
	r := testRenderer(t, map[string]string{"values.yaml": "image: { name: api, tag: x }\nplacement: { providers: [kind] }", "acceptance/values.yaml": "", "claims/a.yaml": orders})
	withPostgres(t, r)
	quotas := filepath.Join(t.TempDir(), "quotas.yaml")
	if err := writeFile(quotas, "environments: { acceptance: { cpu: 8, memory: 16Gi, pods: 50, disk: 50Gi } }\n"); err != nil {
		t.Fatal(err)
	}
	r.Quotas = quotas
	_, err := run(t, r, dir)
	fails(t, err, "")
	stored := ordered + DatabaseID("kind-acc", "team--shop", "orders") + ".yaml"
	claimed, rules := acceptance+"team/shop/api/claims/a.yaml", acceptance+"_cluster/tenants/team--shop/api.yaml"
	first := files(t, dir)
	for _, p := range []string{stored, claimed, rules} {
		if first[p] == "" {
			t.Errorf("no %s in %v", p, first.paths())
		}
	}
	file := filepath.Join(r.ServiceDir, "claims", "a.yaml")
	if err := os.Remove(file); err != nil {
		t.Fatal(err)
	}
	_, err = run(t, r, dir)
	fails(t, err, "")
	left := files(t, dir)
	if left[claimed] != "" || left[rules] != "" || !strings.Contains(left[stored], `stonekey.xyz/unclaimed: "true"`) || !strings.Contains(left[stored], removing["StoredPostgres"]) {
		t.Errorf("without the claim: %v\n%s", left.paths(), left[stored])
	}
	if err := writeFile(file, orders); err != nil {
		t.Fatal(err)
	}
	_, err = run(t, r, dir)
	fails(t, err, "")
	if got := files(t, dir); got[stored] != first[stored] {
		t.Errorf("claimed again:\n%s\nwant\n%s", got[stored], first[stored])
	}
}
