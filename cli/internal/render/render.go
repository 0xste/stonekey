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
	SourceSHA                  string   // the commit it is rendered from
	Providers                  []string // to render now. None means all
	ChartDir, TargetsDir       string   // a chart to use instead of the platform's own (tests), and what the platform sets for each target
	GitOpsURL                  string   // where the hub reads the GitOps repository from, if not the address in the inventory
	Inventory, Regions, Quotas string
	Stderr                     io.Writer
}

// renderer is one render of one service.
type renderer struct {
	Options
	platform *platform
	service  *service
	commit   string // of the platform
	laptop   string // this machine's public signing key, if it has one
	old, out tree
	charts   map[string]string // unpacked older charts, by tag
	work     string            // a folder for files that are only needed now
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

// repoDir is the root of the tenant's repository.
func (o Options) repoDir() string { return filepath.Dir(filepath.Dir(o.ServiceDir)) }
