package render

import (
	"errors"
	"io/fs"
	"maps"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strings"
)

// tree is what is in the GitOps repository, by path. Only clusters/ and the LOCK files.
type tree map[string]string

// readTree reads the GitOps repository. One that doesn't exist yet is empty.
func readTree(dir string) (tree, error) {
	t := tree{}
	err := filepath.WalkDir(dir, func(file string, e fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		in, err := filepath.Rel(dir, file)
		if err != nil {
			return err
		}
		in = filepath.ToSlash(in)
		if e.IsDir() {
			if e.Name() == ".git" || in != "." && !strings.Contains(in, "/") && in != "clusters" {
				return fs.SkipDir
			}
			return nil
		}
		if !e.Type().IsRegular() || !strings.HasPrefix(in, "clusters/") && in != "LOCK" {
			return nil
		}
		content, err := os.ReadFile(file)
		t[in] = string(content)
		return err
	})
	if errors.Is(err, fs.ErrNotExist) {
		return t, nil
	}
	return t, err
}

func (t tree) paths() []string { return slices.Sorted(maps.Keys(t)) }

// lockOver returns the LOCK that covers a path, if any (docs/platform/locks.md).
func (t tree) lockOver(p string) string {
	return LockOver(p, func(file string) bool { _, ok := t[file]; return ok })
}

// LockOver is the same for any place that files are in.
func LockOver(p string, exists func(file string) bool) string {
	for p != "." {
		p = path.Dir(p)
		lock := path.Join(p, "LOCK")
		if exists(lock) {
			return lock
		}
	}
	return ""
}

// hubTenant returns the namespace whose setup on a hub this file is.
func hubTenant(p string) (namespace string, ok bool) {
	part := strings.Split(p, "/")
	if len(part) == 6 && part[1] == "_hub" && part[3] == "tenants" && part[5] == "_tenant.yaml" {
		return part[4], true
	}
	return "", false
}

// match returns the paths of this form, sorted. As in a shell, * is within one folder.
func (t tree) match(pattern string) []string {
	return slices.DeleteFunc(t.paths(), func(p string) bool {
		ok, err := path.Match(pattern, p)
		return err != nil || !ok
	})
}

func writeFile(file, content string) error {
	if err := os.MkdirAll(filepath.Dir(file), 0o755); err != nil {
		return err
	}
	return os.WriteFile(file, []byte(content), 0o644)
}
