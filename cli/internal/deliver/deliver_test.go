package deliver

import (
	"bytes"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"stonekey.xyz/cli/internal/render"
)

// The suite in platform/render/tests/deliver.bats runs whole deliveries, with real setup files. These cover what a tenant may change.

const buckets = "clusters/eks/development/eu-west/_buckets/"

var (
	mine   = render.BucketID("eks", "development", "eu-west", "org--repo", "assets")
	theirs = render.BucketID("eks", "development", "eu-west", "other--repo", "assets")
)

// scratch is a delivery to a repository of its own, with another tenant's bucket in it.
func scratch(t *testing.T) *Delivery {
	t.Helper()
	dir := t.TempDir()
	d := &Delivery{
		Options:    render.Options{GitOpsDir: filepath.Join(dir, "deploy"), SourceSHA: "abc", Stdout: &bytes.Buffer{}, Stderr: &bytes.Buffer{}},
		remote:     "us/deploy",
		repository: "org/repo", namespace: "org--repo",
		clusters: []cluster{
			{Name: "dev", Provider: "eks", Env: "development", Region: "eu-west", Hub: "shared"},
			{Name: "us", Provider: "eks", Env: "production", Region: "us-east", Hub: "prod"},
			{Name: "eu", Provider: "eks", Env: "production", Region: "eu-west", Hub: "prod"},
			{Name: "laptop", Provider: "kind", Env: "production", Region: "eu-west", Hub: "shared"},
		},
	}
	for _, args := range [][]string{{"init", "-q", "--bare", "-b", "main", dir + "/origin"}, {"clone", "-q", dir + "/origin", d.GitOpsDir}} {
		if out, err := exec.Command("git", args...).CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v: %s", args, err, out)
		}
	}
	d.put(t, buckets+theirs+".yaml", bucketFile(theirs, "other--repo", "assets"))
	d.run(t, "add", "-A")
	d.run(t, "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "first")
	d.run(t, "push", "-q", "origin", "HEAD:refs/heads/main")
	t.Setenv("GIT_CONFIG_COUNT", "1")
	t.Setenv("GIT_CONFIG_KEY_0", "commit.gpgsign")
	t.Setenv("GIT_CONFIG_VALUE_0", "false")
	return d
}

func (d *Delivery) run(t *testing.T, args ...string) string {
	t.Helper()
	out, err := d.git(t.Context(), args...)
	if err != nil {
		t.Fatal(err)
	}
	return strings.TrimSpace(out)
}

func (d *Delivery) put(t *testing.T, file, text string) {
	t.Helper()
	if err := write(filepath.Join(d.GitOpsDir, file), text); err != nil {
		t.Fatal(err)
	}
}

// patch saves what was changed, and goes back to a clean checkout.
func (d *Delivery) patch(t *testing.T) string {
	t.Helper()
	d.run(t, "add", "-A")
	text, err := d.git(t.Context(), "diff", "--cached", "--binary")
	if err != nil {
		t.Fatal(err)
	}
	d.run(t, "reset", "-q", "--hard")
	file := filepath.Join(filepath.Dir(d.GitOpsDir), "patch")
	if err := write(file, text); err != nil {
		t.Fatal(err)
	}
	return file
}

func bucketFile(name, tenant, claim string) string {
	return "apiVersion: platform.stonekey.xyz/v1alpha1\nkind: StoredBucket\nmetadata: { name: " + name + ", namespace: stonekey-buckets, labels: { stonekey.xyz/tenant: " +
		tenant + ", stonekey.xyz/logical-name: " + claim + " } }\nspec: {}\n"
}

const databases = "clusters/eks/development/eu-west/dev/_databases/"

func databaseFile(name, tenant, cluster, claim string) string {
	return "apiVersion: platform.stonekey.xyz/v1alpha1\nkind: StoredPostgres\nmetadata: { name: " + name + ", namespace: stonekey-postgres, labels: { stonekey.xyz/tenant: " +
		tenant + ", stonekey.xyz/logical-name: " + claim + " } }\nspec: { cluster: " + cluster + ", tenant: " + tenant + ", name: " + claim + " }\n"
}

func fails(t *testing.T, err error, want string) {
	t.Helper()
	if want == "" && err != nil || want != "" && (err == nil || !strings.Contains(err.Error(), want)) {
		t.Errorf("got error %v, want %q", err, want)
	}
}

func TestCopy(t *testing.T) {
	orders, others := render.DatabaseID("dev", "org--repo", "orders"), render.DatabaseID("dev", "other--repo", "orders")
	database := databaseFile(orders, "org--repo", "dev", "orders")
	dev, us, eu := "clusters/eks/development/eu-west/dev/", "clusters/eks/production/us-east/us/", "clusters/eks/production/eu-west/eu/"
	tests := map[string]struct {
		file, text, region, err string
	}{
		"a workload":                      {dev + "org/repo/api/workload.yaml", "x", "", ""},
		"a claim":                         {dev + "org/repo/api/claims/a.b.yaml", "x", "", ""},
		"another tenant":                  {dev + "other/repo/api/workload.yaml", "x", "", "not allowed for org/repo"},
		"another's setup":                 {dev + "_cluster/tenants/other--repo/api.yaml", "x", "", "not allowed for org/repo"},
		"a lock":                          {dev + "org/repo/LOCK", "x", "", "not allowed for org/repo"},
		"outside clusters/":               {"x/" + dev + "org/repo/api/workload.yaml", "x", "", "not allowed for org/repo"},
		"a line break in a name":          {dev + "org/repo/api/claims/a\nb.yaml", "x", "", "not allowed for org/repo"},
		"production":                      {us + "org/repo/api/workload.yaml", "x", "", "not allowed for org/repo"},
		"production on a laptop":          {"clusters/kind/production/eu-west/laptop/org/repo/api/workload.yaml", "x", "", "not allowed for org/repo"},
		"a region":                        {us + "org/repo/api/workload.yaml", "x", "us-east", ""},
		"another region":                  {eu + "org/repo/api/workload.yaml", "x", "us-east", "not allowed for org/repo"},
		"not production":                  {dev + "org/repo/api/workload.yaml", "x", "us-east", "not allowed for org/repo"},
		"its bucket":                      {buckets + mine + ".yaml", bucketFile(mine, "org--repo", "assets"), "", ""},
		"a bucket that is called another": {buckets + mine + ".yaml", bucketFile(theirs, "org--repo", "assets"), "", "is not its bucket"},
		"a name it can't get":             {buckets + "finance.yaml", bucketFile("finance", "org--repo", "assets"), "", "is not its bucket"},
		"another's bucket in its own":     {buckets + mine + ".yaml", bucketFile(mine, "org--repo", "assets") + "---\n" + bucketFile(theirs, "other--repo", "assets"), "", "is not its bucket"},
		"two tenants in one label":        {buckets + mine + ".yaml", strings.Replace(bucketFile(mine, "org--repo", "assets"), "labels: {", "labels: { stonekey.xyz/tenant: other--repo,", 1), "", "is not its bucket"},
		"take a bucket over":              {buckets + theirs + ".yaml", bucketFile(theirs, "org--repo", "assets"), "", "is another tenant's"},
		"no bucket":                       {buckets + mine + ".yaml", strings.Replace(bucketFile(mine, "org--repo", "assets"), "StoredBucket", "ClusterRole", 1), "", "is not its bucket"},
		"its database":                    {databases + orders + ".yaml", database, "", ""},
		"a database that says production": {databases + orders + ".yaml", databaseFile(orders, "org--repo", "us", "orders"), "", "is not its database"},
		"a database in another's space":   {databases + orders + ".yaml", strings.Replace(database, "cluster: dev, tenant: org--repo", "cluster: dev, tenant: other--repo", 1), "", "is not its database"},
		"another database than it says":   {databases + orders + ".yaml", strings.Replace(database, "org--repo, name: orders", "org--repo, name: other", 1), "", "is not its database"},
		"a database by another's name":    {databases + others + ".yaml", databaseFile(others, "org--repo", "dev", "orders"), "", "is not its database"},
		"a bucket among the databases":    {databases + orders + ".yaml", bucketFile(orders, "org--repo", "orders"), "", "is not its database"},
		"a database among the buckets":    {buckets + mine + ".yaml", databaseFile(mine, "org--repo", "dev", "assets"), "", "is not its bucket"},
		"a folder in the databases":       {databases + "x/" + orders + ".yaml", database, "", "not allowed for org/repo"},
	}
	for name, tt := range tests {
		t.Run(name, func(t *testing.T) {
			d := scratch(t)
			before := d.run(t, "rev-parse", "HEAD")
			d.put(t, tt.file, tt.text)
			fails(t, d.copy(t.Context(), d.patch(t), tt.region), tt.err)
			now := d.run(t, "ls-remote", "origin", "refs/heads/main")
			if pushed := !strings.HasPrefix(now, before); pushed != (tt.err == "") {
				t.Errorf("pushed: %v", pushed)
			}
		})
	}
}

func TestCopyOthers(t *testing.T) {
	workload := "clusters/eks/development/eu-west/dev/org/repo/api/workload.yaml"
	t.Run("delete another's bucket", func(t *testing.T) {
		d := scratch(t)
		if err := os.Remove(filepath.Join(d.GitOpsDir, buckets+theirs+".yaml")); err != nil {
			t.Fatal(err)
		}
		fails(t, d.Copy(t.Context(), d.patch(t)), "is another tenant's")
	})
	t.Run("delete its own bucket", func(t *testing.T) {
		d := scratch(t)
		d.put(t, buckets+mine+".yaml", bucketFile(mine, "org--repo", "assets"))
		d.run(t, "add", "-A")
		d.run(t, "-c", "user.name=x", "-c", "user.email=x", "commit", "-qm", "x")
		d.run(t, "push", "-q", "origin", "HEAD:refs/heads/main")
		if err := os.Remove(filepath.Join(d.GitOpsDir, buckets+mine+".yaml")); err != nil {
			t.Fatal(err)
		}
		fails(t, d.Copy(t.Context(), d.patch(t)), mine+".yaml can't be deleted")
	})
	t.Run("delete its own database", func(t *testing.T) {
		d := scratch(t)
		file := databases + render.DatabaseID("dev", "org--repo", "orders") + ".yaml"
		d.put(t, file, databaseFile(render.DatabaseID("dev", "org--repo", "orders"), "org--repo", "dev", "orders"))
		d.run(t, "add", "-A")
		d.run(t, "-c", "user.name=x", "-c", "user.email=x", "commit", "-qm", "x")
		d.run(t, "push", "-q", "origin", "HEAD:refs/heads/main")
		if err := os.Remove(filepath.Join(d.GitOpsDir, file)); err != nil {
			t.Fatal(err)
		}
		fails(t, d.Copy(t.Context(), d.patch(t)), "can't be deleted")
	})
	t.Run("delete its own setup", func(t *testing.T) {
		d := scratch(t)
		file := "clusters/eks/development/eu-west/dev/_cluster/tenants/org--repo/_tenant.yaml"
		d.put(t, file, "x")
		d.run(t, "add", "-A")
		d.run(t, "-c", "user.name=x", "-c", "user.email=x", "commit", "-qm", "x")
		d.run(t, "push", "-q", "origin", "HEAD:refs/heads/main")
		if err := os.Remove(filepath.Join(d.GitOpsDir, file)); err != nil {
			t.Fatal(err)
		}
		fails(t, d.Copy(t.Context(), d.patch(t)), file+" can't be deleted")
	})
	t.Run("a link", func(t *testing.T) {
		d := scratch(t)
		d.put(t, filepath.Dir(workload)+"/RENDER_INFO", "x")
		if err := os.Symlink("/etc/hosts", filepath.Join(d.GitOpsDir, workload)); err != nil {
			t.Fatal(err)
		}
		fails(t, d.Copy(t.Context(), d.patch(t)), "not allowed for org/repo: "+workload)
	})
	t.Run("held", func(t *testing.T) {
		d := scratch(t)
		d.put(t, workload, "x")
		patch := d.patch(t)
		if err := write(patch+".held", "beta held\n"); err != nil {
			t.Fatal(err)
		}
		d.RunURL = "https://example.com/1"
		fails(t, d.Copy(t.Context(), patch), "beta held") // after the rest is deployed
		want := "stonekey-bot chore: deploy org/repo\n\nSource: org/repo@abc\nChecks: passed (https://example.com/1)"
		if got := d.run(t, "log", "-1", "--format=%an %B", "origin/main"); got != want {
			t.Errorf("the commit says %q", got)
		}
	})
}

func TestProduction(t *testing.T) {
	d := scratch(t)
	tenant := "clusters/_hub/prod/tenants/org--repo/"
	tests := []struct {
		path, region string
		want         bool
	}{
		{tenant + "_tenant.yaml", "", true},
		{tenant + "api/_owners.yaml", "", true},
		{tenant + "_tenant.yaml", "us-east", true}, // the first that needs it
		{tenant + "_tenant.yaml", "eu-west", false},
		{tenant + "api/production/us.yaml", "us-east", true},
		{tenant + "api/production/eu.yaml", "us-east", false},
		{"clusters/_hub/shared/tenants/org--repo/_tenant.yaml", "", false},
		{"clusters/_hub/shared/tenants/org--repo/api/production/laptop.yaml", "", true},
		{"clusters/eks/production/eu-west/_buckets/x.yaml", "eu-west", true},
		{"clusters/eks/production", "", false},
	}
	for _, tt := range tests {
		if got := matches(d.production(tt.region), tt.path); got != tt.want {
			t.Errorf("%s in production %q: %v", tt.path, tt.region, got)
		}
	}
}
