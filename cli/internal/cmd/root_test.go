package cmd

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestVersion(t *testing.T) {
	var b strings.Builder
	c := newRoot()
	c.SetOut(&b)
	c.SetArgs([]string{"--version"})
	if err := c.Execute(); err != nil || !strings.Contains(b.String(), Version) {
		t.Errorf("--version said %q, %v", b.String(), err)
	}
}

// Without --root, it is the checkout around the current folder.
func TestFindRoot(t *testing.T) {
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	in := filepath.Join(dir, "platform", "inventory")
	if err := os.MkdirAll(in, 0o755); err != nil {
		t.Fatal(err)
	}
	t.Chdir(in)
	if got, err := findRoot(""); err == nil {
		t.Errorf("findRoot() = %s outside a checkout", got)
	}
	if err := os.WriteFile(filepath.Join(in, "platform.yaml"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	if got, err := findRoot(""); err != nil || got != dir {
		t.Errorf("findRoot() = %s, %v, want %s", got, err, dir)
	}
}
