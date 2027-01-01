package check

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The suite in platform/render/tests/validate.bats runs all of it, with the programs it needs. These cover our own parts.

func write(t *testing.T, file, text string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(file), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(file, []byte(text), 0o644); err != nil {
		t.Fatal(err)
	}
}

// fails checks for an error that says want, or for none if want is empty.
func fails(t *testing.T, err error, want string) {
	t.Helper()
	if want == "" && err != nil || want != "" && (err == nil || !strings.Contains(err.Error(), want)) {
		t.Errorf("got error %v, want %q", err, want)
	}
}

func TestCopyInput(t *testing.T) {
	link := func(t *testing.T, to, file string) {
		t.Helper()
		if err := os.Symlink(to, file); err != nil {
			t.Fatal(err)
		}
	}
	tests := map[string]struct {
		change func(t *testing.T, dir string)
		err    string
	}{
		"as it should be":     {func(*testing.T, string) {}, ""},
		"another kind":        {func(t *testing.T, dir string) { write(t, dir+"/.gitleaksignore", "") }, `".gitleaksignore"`},
		"too large":           {func(t *testing.T, dir string) { write(t, dir+"/big.yaml", strings.Repeat("#", maxFile+1)) }, `"big.yaml"`},
		"as large as allowed": {func(t *testing.T, dir string) { write(t, dir+"/big.yaml", strings.Repeat("#", maxFile)) }, ""},
		"a link to a file":    {func(t *testing.T, dir string) { link(t, "/etc/hosts", dir+"/claims/x.yaml") }, `"claims/x.yaml"`},
		"a link to a folder":  {func(t *testing.T, dir string) { link(t, t.TempDir(), dir+"/x.yaml") }, `"x.yaml"`},
		"empty": {func(t *testing.T, dir string) {
			if err := os.RemoveAll(dir); err != nil {
				t.Fatal(err)
			}
			if err := os.MkdirAll(dir+"/claims", 0o755); err != nil {
				t.Fatal(err)
			}
		}, "api/ is empty"},
		"a link itself": {func(t *testing.T, dir string) {
			if err := os.Rename(dir, dir+"2"); err != nil {
				t.Fatal(err)
			}
			link(t, dir+"2", dir)
		}, "can't be a symlink"},
	}
	for name, tt := range tests {
		t.Run(name, func(t *testing.T) {
			dir, to := filepath.Join(t.TempDir(), ".stonekey", "api"), filepath.Join(t.TempDir(), "api")
			write(t, dir+"/values.yaml", "a: 1")
			write(t, dir+"/claims/b.yaml", "b: 1")
			tt.change(t, dir)
			// With a slash at the end, a link looks like the folder it leads to.
			fails(t, copyInput(dir+"/", to), tt.err)
			if got, err := os.ReadFile(to + "/claims/b.yaml"); tt.err == "" && (err != nil || string(got) != "b: 1") {
				t.Errorf("the copy has %q, %v", got, err)
			}
		})
	}
	dir := filepath.Join(t.TempDir(), "code", "api")
	write(t, dir+"/values.yaml", "")
	fails(t, copyInput(dir, t.TempDir()), "a service is a folder in .stonekey/")
}

func TestOutput(t *testing.T) {
	good := "x@sha256:" + strings.Repeat("a", 64)
	workload := func(namespace, image string) string {
		return "kind: Deployment\nmetadata: { namespace: " + namespace + " }\nspec: { template: { spec: { initContainers: [{ image: '" + image + "' }], containers: [{ image: '" + good + "' }] } } }\n"
	}
	claim := "kind: Bucket\nmetadata: { namespace: a--b }\n"
	tests := map[string]struct{ workload, claim, err string }{
		"fine":                       {workload("a--b", good) + "---\n# nothing\n", claim, ""},
		"another namespace":          {workload("a--b", good) + "---\nkind: Role\nmetadata: { namespace: kube-system }\n", claim, "Role in namespace kube-system"},
		"no namespace":               {workload("a--b", good) + "---\nkind: ClusterRole\nmetadata: { name: x }\n", claim, "ClusterRole in namespace (none)"},
		"a claim in another":         {workload("a--b", good), strings.Replace(claim, "a--b", "c--d", 1), "Bucket in namespace c--d"},
		"a tag only":                 {workload("a--b", "nginx:1"), claim, "needs a digest (image.digest, from the summary of your build): nginx:1"},
		"a digest that is too short": {workload("a--b", "nginx@sha256:abc"), claim, "nginx@sha256:abc"},
	}
	for name, tt := range tests {
		t.Run(name, func(t *testing.T) {
			dir := t.TempDir()
			service := filepath.Join(dir, "clusters", "kind", "acceptance", "eu-central", "c", "a", "b", "api")
			write(t, filepath.Join(dir, "clusters", "_hub", "h", "tenants", "a--b", "_tenant.yaml"), "")
			write(t, service+"/workload.yaml", tt.workload)
			write(t, service+"/claims/x.yaml", tt.claim)
			o, err := readOutput(dir)
			fails(t, err, "")
			fails(t, o.check(), tt.err)
		})
	}
	_, err := readOutput(t.TempDir())
	fails(t, err, "nothing was rendered")
}

func TestWriteSchemas(t *testing.T) {
	root, err := filepath.Abs("../../..")
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	fails(t, writeSchemas(root, dir), "")
	text, err := os.ReadFile(dir + "/bucket_v1alpha1.json")
	fails(t, err, "")
	type object struct {
		Closed     *bool `json:"additionalProperties"`
		Properties map[string]object
	}
	var got object
	fails(t, json.Unmarshal(text, &got), "")
	spec := got.Properties["spec"]
	if spec.Closed == nil || *spec.Closed || spec.Properties["lifecycle"].Closed == nil || *spec.Properties["lifecycle"].Closed {
		t.Errorf("unknown fields aren't refused: %s", text)
	}
	if _, ok := spec.Properties["crossplane"]; !ok || got.Closed != nil {
		t.Errorf("the renderer's own fields are refused: %s", text)
	}
	if _, err := os.Stat(dir + "/secret_v1alpha1.json"); err != nil {
		t.Error(err)
	}
}

func TestKubernetes(t *testing.T) {
	for text, want := range map[string]string{"kubernetes: 1.35.8": "", "repository: a/b": "must be an exact version", `kubernetes: "1.35"`: "must be an exact version"} {
		root := t.TempDir()
		write(t, root+"/platform/inventory/platform.yaml", text)
		_, err := kubernetes(root)
		fails(t, err, want)
	}
}
