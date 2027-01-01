package deliver

import (
	"os"
	"path/filepath"
	"testing"
)

// What is saved for each part, and that a second delivery of the same has nothing to do.
func TestSave(t *testing.T) {
	d := scratch(t)
	dev, us := "clusters/eks/development/eu-west/dev/org/repo/api/workload.yaml", "clusters/eks/production/us-east/us/org/repo/api/workload.yaml"
	d.put(t, dev, "x")
	d.put(t, us, "x")
	d.run(t, "add", "-A")
	for _, committed := range []bool{false, true} {
		if committed {
			d.run(t, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "delivered")
		}
		changes, err := d.changes(t.Context())
		if err != nil {
			t.Fatal(err)
		}
		for _, region := range append(d.regions(), "") {
			file, files := filepath.Join(t.TempDir(), "patch"), d.production(region)
			if err := d.save(t.Context(), file, changes, func(c change) bool { return matches(files, c.path) == (region != "") }); err != nil {
				t.Fatal(err)
			}
			info, err := os.Stat(file)
			if err != nil {
				t.Fatal(err)
			}
			if want := !committed && region != "eu-west"; (info.Size() > 0) != want {
				t.Errorf("region %q, committed %v: a patch of %d bytes", region, committed, info.Size())
			}
		}
	}
}
