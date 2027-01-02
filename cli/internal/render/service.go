package render

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
)

// service is who is rendered.
type service struct {
	name       string
	source     string // <org>/<repo> as GitHub writes it, which is how a signature has it
	repository string // the same in lower case, or the first name of a renamed one
	namespace  string // <org>--<repo>
	id         string // the host's ID of the repository
}

var (
	// "--" separates the parts of Argo CD's application names, so no name has it.
	serviceName    = regexp.MustCompile(`^[a-z][a-z0-9]*(-[a-z0-9]+)*$`)
	repositoryName = regexp.MustCompile(`^[a-z0-9]+(-[a-z0-9]+)*/[a-z0-9]+(-[a-z0-9]+)*$`)
	repositoryID   = regexp.MustCompile(`(?m)^    stonekey\.xyz/repository-id: "([0-9]+)"$`)
)

// kindNamespaces are the endings of a tenant's own namespaces for one kind of thing: team--shop--postgres. Claims of these kinds go in there.
var kindNamespaces = []string{"--postgres"}

// NamespaceOf is the namespace of a repository's services.
func NamespaceOf(repository string) string { return strings.Replace(repository, "/", "--", 1) }

// readService works out whose service it is: the folder's name, in the repository that was fetched or is checked out. It refuses a name that
// belongs to another repository.
func (r *renderer) readService(ctx context.Context) (*service, error) {
	s := &service{name: filepath.Base(r.ServiceDir), id: r.RepositoryID, source: r.Repository}
	if filepath.Base(filepath.Dir(r.ServiceDir)) != ".stonekey" {
		return nil, fmt.Errorf("%s: a service is a folder in .stonekey/", r.ServiceDir)
	}
	if s.source == "" {
		if s.source = Origin(ctx, r.ServiceDir); s.source == "" {
			return nil, fmt.Errorf("set REPOSITORY to <org>/<repo>, as %s has no origin", r.ServiceDir)
		}
	}
	if !serviceName.MatchString(s.name) || len(s.name) > 53 {
		return nil, fmt.Errorf("service name '%s' must start with a letter, with only letters, digits and single dashes, at most 53 characters", s.name)
	}
	if strings.Trim(s.id, "0123456789") != "" {
		return nil, fmt.Errorf("REPOSITORY_ID '%s' must be a number", s.id)
	}
	s.repository = strings.ToLower(s.source)
	if first := r.firstName(s.id); first != "" && first != s.repository {
		fmt.Fprintf(r.Stderr, "note: %s was deployed as %s and keeps that name (repository ID %s)\n", s.repository, first, s.id)
		s.repository = first
	}
	s.namespace = NamespaceOf(s.repository)
	if !repositoryName.MatchString(s.repository) || len(s.namespace) > 63 {
		return nil, fmt.Errorf("repository '%s' must be <org>/<repo>, only letters, digits and single dashes, at most 62 characters", s.repository)
	}
	known := false
	for _, p := range r.old.paths() {
		if ns, ok := hubTenant(p); ok && ns == s.namespace {
			known = true
			if m := repositoryID.FindStringSubmatch(r.old[p]); m != nil && m[1] != s.id {
				return nil, fmt.Errorf("%s belongs to repository ID %s, not '%s'", s.repository, m[1], s.id)
			}
		}
	}
	// Its namespaces can't be renamed later, so a new one has to fit with every ending. Those already there keep theirs.
	for _, ending := range kindNamespaces {
		if !known && len(s.namespace+ending) > 63 {
			return nil, fmt.Errorf("repository '%s' is too long for a new tenant, at most %d characters: it may get a namespace %s%s, and 63 is the limit", s.repository, 62-len(ending), s.namespace, ending)
		}
	}
	return s, nil
}

var originURL = regexp.MustCompile(`^.*[:/]([^/:]+/[^/]+?)(\.git)?/?$`)

// Origin returns <org>/<repo> of the checkout a folder is in, or nothing.
func Origin(ctx context.Context, dir string) string {
	url, err := Git(ctx, dir, "remote", "get-url", "origin")
	if err != nil {
		return ""
	}
	if m := originURL.FindStringSubmatch(strings.TrimSpace(url)); m != nil {
		return m[1]
	}
	return ""
}

// firstName is what the repository with this ID was called when it was first deployed.
func (r *renderer) firstName(id string) string {
	if id == "" {
		return ""
	}
	for _, p := range r.old.paths() {
		if ns, ok := hubTenant(p); ok {
			if m := repositoryID.FindStringSubmatch(r.old[p]); m != nil && m[1] == id {
				return strings.Replace(ns, "--", "/", 1)
			}
		}
	}
	return ""
}

// valueFiles are the service's own values in these folders of its own, where there are any.
func (r *renderer) valueFiles(folders ...string) []string {
	var files []string
	for _, in := range folders {
		f := filepath.Join(r.ServiceDir, in, "values.yaml")
		if info, err := os.Stat(f); err == nil && info.Mode().IsRegular() {
			files = append(files, f)
		}
	}
	return files
}

// overlays are the folders of a service that count for a cluster, later ones on top.
func (t target) overlays() []string {
	return []string{".", t.Env, filepath.Join(t.Env, t.Region)}
}

// layers are the values files for a cluster, except the platform's own last one: what the platform sets for the target, then the service's.
func (r *renderer) layers(t target) ([]string, error) {
	f := filepath.Join(r.TargetsDir, t.Target+".yaml")
	if _, err := os.Stat(f); err != nil {
		return nil, fmt.Errorf("target '%s' (cluster %s): %s not found", t.Target, t.Name, f)
	}
	return append([]string{f}, r.valueFiles(t.overlays()...)...), nil
}
