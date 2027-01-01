// Package render turns a service's folder into the files that Argo CD applies, for every cluster it runs on.
//
// It replaces platform/render/stonekey-render.sh, and is not used yet (cli/README.md).
package render

import (
	"io"
	"os"
	"path/filepath"
)

// Options says what to render and where to.
type Options struct {
	Root, ServiceDir           string   // the Stonekey checkout, and <repo>/.stonekey/<service>
	Repository, RepositoryID   string   // what was really fetched: <org>/<repo>, and the host's ID of it
	Providers                  []string // to render now. None means all
	Inventory, Regions, Quotas string
	Stderr                     io.Writer
}

// renderer is one render of one service.
type renderer struct {
	Options
	platform *platform
	service  *service
	old      tree
}

// rel shortens a path inside the platform's checkout.
func (r *renderer) rel(p string) string {
	if in, err := filepath.Rel(r.Root, p); err == nil && filepath.IsLocal(in) {
		return in
	}
	return p
}

func exists(file string) bool {
	_, err := os.Stat(file)
	return err == nil
}
