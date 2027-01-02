package deliver

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"stonekey.xyz/cli/internal/render"
)

func postgres(name string) string {
	return "apiVersion: platform.stonekey.xyz/v1alpha1\nkind: Postgres\nmetadata: { name: " + name + " }\nspec: { majorVersion: \"18\", resources: { cpu: 50m, memory: 256Mi, diskSize: 1Gi } }\n"
}

// A tenant's setup, rendered as the other job does, is accepted only as it is. It uses the platform's real files, and helm.
func TestSetup(t *testing.T) {
	root, err := filepath.Abs("../../..")
	if err != nil {
		t.Fatal(err)
	}
	d := scratch(t)
	in := filepath.Join(root, "platform", "inventory")
	o := d.Options
	o.Root, o.Repository, o.RepositoryID = root, "Org/Repo", "42"
	o.Inventory, o.Regions, o.Quotas = filepath.Join(in, "clusters.yaml"), filepath.Join(in, "regions.yaml"), filepath.Join(in, "quotas.yaml")
	o.TargetsDir, o.Providers, o.Monorepo = filepath.Join(root, "platform", "targets"), []string{"kind"}, true
	if d, err = New(t.Context(), o); err != nil {
		t.Fatal(err)
	}
	o = d.Options
	repo := filepath.Join(t.TempDir(), "tenant")
	o.ServiceDir, o.ChartDir = filepath.Join(repo, ".stonekey", "api"), filepath.Join(t.TempDir(), "chart")
	for file, text := range map[string]string{
		filepath.Join(o.ChartDir, "Chart.yaml"):                   "apiVersion: v2\nname: none\nversion: 0.0.0\n",
		filepath.Join(repo, "CODEOWNERS"):                         "/.stonekey/api/ @amy\n* @lead @org/team\n",
		filepath.Join(o.ServiceDir, "values.yaml"):                "placement: { providers: [kind] }\nnetwork: { allowFrom: [acme/a-b], allowTo: { tenants: [acme/pay], hosts: [api.example.com], ranges: [{ cidr: 203.0.113.0/24, port: 5432 }] } }",
		filepath.Join(o.ServiceDir, "development", "values.yaml"): "",
		filepath.Join(o.ServiceDir, "acceptance", "values.yaml"):  "",
		filepath.Join(o.ServiceDir, "claims", "b.yaml"):           "apiVersion: platform.stonekey.xyz/v1alpha1\nkind: Bucket\nmetadata: { name: assets }\n",
		// The file names are in the other order.
		filepath.Join(o.ServiceDir, "claims", "c.yaml"): postgres("orders"), filepath.Join(o.ServiceDir, "claims", "d.yaml"): postgres("archive"),
	} {
		if err := write(file, text); err != nil {
			t.Fatal(err)
		}
	}
	if err := render.Run(t.Context(), o); err != nil {
		t.Fatal(err)
	}
	d.run(t, "add", "-A")
	changes, err := d.changes(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	fails(t, d.allowed(t.Context(), ""), "")

	files, reached := 0, 0
	for _, c := range changes {
		if !setupFile.MatchString(c.path) {
			continue
		}
		files++
		t.Run(c.path, func(t *testing.T) {
			was, err := os.ReadFile(filepath.Join(d.GitOpsDir, c.path))
			if err != nil {
				t.Fatal(err)
			}
			d.put(t, c.path, string(was)+"---\napiVersion: rbac.authorization.k8s.io/v1\nkind: ClusterRoleBinding\nmetadata: { name: x }\n")
			d.run(t, "add", "-A")
			fails(t, d.allowed(t.Context(), ""), c.path+" is not what the platform makes")
			// Another team's database, in the place of its own.
			if theirs := strings.Replace(string(was), "org--repo--postgres, cnpg.io", "other--repo--postgres, cnpg.io", 1); theirs != string(was) {
				reached++
				d.put(t, c.path, theirs)
				d.run(t, "add", "-A")
				fails(t, d.allowed(t.Context(), ""), c.path+" is not what the platform makes")
			}
			d.put(t, c.path, string(was))
			d.run(t, "add", "-A")
		})
	}
	if files < 5 { // both setups, the owners, the cloud role and the network rules
		t.Errorf("only %d setup files", files)
	}
	if reached != 2 { // development and acceptance
		t.Errorf("%d files with a rule for a database", reached)
	}
	if left, err := filepath.Glob(filepath.Join(filepath.Dir(d.GitOpsDir), "setup.*")); err != nil || len(left) > 0 {
		t.Errorf("left behind: %v, %v", left, err)
	}
}
