// Package render turns a service's folder into the files that Argo CD applies, for every cluster it runs on.
//
// It writes under clusters/<provider>/, replacing what the service had there:
//
//	<env>/<region>/<cluster>/<org>/<repo>/<service>/          the workload, for that cluster
//	<env>/<region>/<cluster>/<org>/<repo>/<service>/claims/   its claims, for the hub
//	<env>/<region>/<cluster>/_databases/<database>.yaml       the databases it claims, for the hub
//	<env>/<region>/_buckets/<bucket>.yaml                     the buckets it claims, for the hub. Not under a cluster, so they
//	                                                          stay when the service moves to another one
//	<env>/<region>/<cluster>/_cluster/tenants/<org>--<repo>/  the tenant's setup on that cluster
//
// and in clusters/_hub/<hub>/tenants/<org>--<repo>/, for each hub that looks after one of those clusters, the tenant's setup there.
package render

import (
	"context"
	"fmt"
	"io"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strings"
)

// Options says what to render and where to. The command documents each.
type Options struct {
	Version                             string // of this program
	Root, ServiceDir                    string
	Repository, RepositoryID, SourceSHA string
	GitOpsDir, GitOpsURL                string
	Monorepo, NoCommit                  bool
	Providers                           []string
	ChartDir, TargetsDir                string
	Inventory, Regions, Quotas          string
	Stdout, Stderr                      io.Writer
}

// HeldError says that a LOCK held part of the render. The rest is written.
type HeldError struct{ Locks []string }

func (e *HeldError) Error() string { return strings.Join(e.Locks, "\n") }

// renderer is one render of one service.
type renderer struct {
	Options
	platform *platform
	service  *service
	commit   string // of the platform
	laptop   string // this machine's public signing key, if it has one
	old, out tree
	charts   map[string]string // unpacked older charts, by tag
	work     string
}

// Run renders the service, and commits the result.
func Run(ctx context.Context, o Options) error {
	r := &renderer{Options: o, out: tree{}, charts: map[string]string{}}
	for _, dir := range []*string{&r.ServiceDir, &r.GitOpsDir} {
		abs, err := filepath.Abs(*dir)
		if err != nil {
			return err
		}
		*dir = abs
	}
	var err error
	if r.work, err = os.MkdirTemp("", "stonekey-"); err != nil {
		return err
	}
	defer os.RemoveAll(r.work)
	if r.old, err = readTree(r.GitOpsDir); err != nil {
		return err
	}
	key, err := os.ReadFile(filepath.Join(filepath.Dir(r.GitOpsDir), "signing", "cosign.pub"))
	if err != nil && !os.IsNotExist(err) {
		return err
	}
	r.laptop = strings.TrimSpace(string(key))

	if r.service, err = r.readService(ctx); err != nil {
		return err
	}
	r.commit = r.platformCommit(ctx)
	if r.platform, err = loadPlatform(o); err != nil {
		return err
	}
	where, err := r.place()
	if err != nil {
		return err
	}
	if len(where.targets) == 0 {
		fmt.Fprintf(r.Stderr, "note: %s doesn't list %s, nothing to render\n", r.service.name, strings.Join(o.Providers, " "))
		return nil
	}
	for _, t := range where.targets {
		if err := r.renderTarget(ctx, t); err != nil {
			return err
		}
	}
	if err := r.hubTenancy(where.targets); err != nil {
		return err
	}
	return r.write(ctx, where)
}

// renderTarget renders the service for one cluster.
func (r *renderer) renderTarget(ctx context.Context, t target) error {
	s := r.service
	layers, err := r.layers(t)
	if err != nil {
		return err
	}
	chart, err := r.pickChart(ctx, t)
	if err != nil {
		return err
	}
	claims, err := r.claims(t)
	if err != nil {
		return err
	}
	identity, err := r.identity(t, chart, claims)
	if err != nil {
		return err
	}
	workload, err := r.template(ctx, t, chart, append(slices.Clone(layers), identity))
	if err != nil {
		return err
	}
	dir := path.Join(t.dir(), s.repository, s.name)
	if err := r.checkSelectors(t, r.old[dir+"/workload.yaml"], workload); err != nil {
		return err
	}
	if err := r.stored(t, claims); err != nil {
		return err
	}
	quota, err := r.checkQuota(t, workload)
	if err != nil {
		return err
	}
	info, err := r.info(t, chart, layers)
	if err != nil {
		return err
	}
	r.out[dir+"/workload.yaml"] = workload
	r.out[dir+"/RENDER_INFO"] = info
	for _, c := range claims {
		text, err := encode(c.docs...)
		if err != nil {
			return err
		}
		r.out[dir+"/claims/"+c.file] = text
	}
	if err := r.clusterTenancy(t, quota); err != nil {
		return err
	}
	fmt.Fprintf(r.Stdout, "rendered %s/%s/%s/%s/%s/%s (%s, %s) with chart %s %s, platform %s\n",
		t.Provider, t.Env, t.Region, t.Name, s.repository, s.name, t.Target, t.mode(), chart.name, chart.version, r.commit)
	if err := r.networkRules(t, layers, claims); err != nil {
		return err
	}
	return r.cloudRole(t, claims)
}

// repoDir is the root of the tenant's repository.
func (o Options) repoDir() string { return filepath.Dir(filepath.Dir(o.ServiceDir)) }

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
