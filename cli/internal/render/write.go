package render

import (
	"context"
	"errors"
	"fmt"
	"maps"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"slices"
	"strings"
)

// write replaces the service's files with the new ones, and drops setup that nobody uses any more.
func (r *renderer) write(ctx context.Context, where *placement) error {
	next := maps.Clone(r.old)
	if err := r.removeOld(next, where); err != nil {
		return err
	}
	maps.Copy(next, r.out)
	dropUnusedOnClusters(next)
	locks := r.hold(next)
	r.dropUnusedOnHubs(next)
	if err := r.save(ctx, next); err != nil {
		return err
	}
	if len(locks) > 0 {
		return &HeldError{locks}
	}
	return nil
}

// NotRemoved starts a line about what is still in the GitOps repository without being asked for. Whether it runs depends on the cluster.
const NotRemoved = "not removed: "

// removeOld removes what the service had where it is rendered now. Where it doesn't ask to run any more it keeps running as it is, until the
// platform removes it (docs/platform/where-a-service-runs.md). Its buckets and databases stay too, without a claim (docs/platform/unclaimed.md).
func (r *renderer) removeOld(next tree, where *placement) error {
	s := r.service
	rendered := func(provider, env string) bool {
		return slices.Contains(where.providers, provider) && where.mayRun(provider, env)
	}
	ours := "/" + s.repository + "/" + s.name + "/"
	left := map[string]bool{}
	for _, p := range next.paths() {
		part := strings.Split(p, "/")
		if len(part) < 6 || path.Base(p) == "LOCK" {
			continue
		}
		if part[1] == "_hub" {
			// Files of clusters that aren't rendered now stay, and the owners' while their hub has one of those.
			if part[4] == s.namespace && part[5] == s.name && !r.staysOnHub(part, where) {
				delete(next, p)
			}
			continue
		}
		provider, env := part[1], part[2]
		var mine bool
		stored := part[4] == "_buckets" || part[5] == "_databases"
		switch {
		case stored:
			mine = slices.ContainsFunc(strings.Split(next[p], "\n"), func(line string) bool {
				return (strings.HasPrefix(line, "# Bucket ") || strings.HasPrefix(line, "# Postgres ")) && strings.HasSuffix(line, " of "+s.namespace+"/"+s.name)
			})
		case part[5] == "_cluster":
			mine = strings.HasSuffix(p, "/_cluster/tenants/"+s.namespace+"/"+s.name+".yaml")
		default:
			mine = strings.HasPrefix(strings.TrimPrefix(p, path.Join(part[:5]...)), ours)
			if mine && path.Base(p) == "workload.yaml" && !where.mayRun(provider, env) {
				left[fmt.Sprintf(NotRemoved+"%s, %s on %s. The service doesn't ask for it any more: ask the platform to remove it", s.name, env, provider)] = true
			}
		}
		if !mine || !rendered(provider, env) {
			continue
		}
		if !stored {
			delete(next, p)
			continue
		}
		var err error
		if next[p], err = unclaimed(next[p]); err != nil {
			return fmt.Errorf("%s: %w", p, err)
		}
	}
	for _, line := range slices.Sorted(maps.Keys(left)) {
		fmt.Fprintln(r.Stderr, line)
	}
	return nil
}

// staysOnHub says whether a service's file on a hub belongs to clusters that aren't rendered now.
func (r *renderer) staysOnHub(part []string, where *placement) bool {
	hub, file := part[2], part[len(part)-1]
	return slices.ContainsFunc(r.platform.workloads(), func(c Cluster) bool {
		if file == "_owners.yaml" {
			return c.Hub == hub && !slices.Contains(where.providers, c.Provider)
		}
		return file == c.Name+".yaml" && (!slices.Contains(where.providers, c.Provider) || !where.mayRun(c.Provider, part[6]))
	})
}

// dropUnusedOnClusters drops a tenant's setup on a cluster where it has no service left.
func dropUnusedOnClusters(next tree) {
	used := map[string]bool{}
	for p := range next {
		if part := strings.Split(p, "/"); len(part) > 7 && part[1] != "_hub" && part[5] != "_cluster" && path.Base(p) != "LOCK" {
			used[path.Join(part[:5]...)+" "+part[5]+"--"+part[6]] = true
		}
	}
	for p := range next {
		if part := strings.Split(p, "/"); len(part) > 7 && part[5] == "_cluster" && part[6] == "tenants" && !used[path.Join(part[:5]...)+" "+part[7]] {
			delete(next, p)
		}
	}
}

// dropUnusedOnHubs does the same on hubs. A tenant with a repository ID stays, so nobody else can take the name and whatever data is left under it.
func (r *renderer) dropUnusedOnHubs(next tree) {
	for p := range next {
		namespace, ok := hubTenant(p)
		if !ok || repositoryID.MatchString(next[p]) {
			continue
		}
		hub, used := strings.Split(p, "/")[2], false
		for other := range next {
			if part := strings.Split(other, "/"); len(part) > 7 && part[1] != "_hub" && part[5]+"--"+part[6] == namespace {
				of := r.platform.hubOf(part[4])
				used = used || of == hub || of == "" // one no longer in the inventory counts for every hub
			}
		}
		if !used {
			delete(next, p)
		}
	}
}

// hold puts back what a LOCK covers, and returns what it held. One locked change holds its whole environment, everywhere, so that its
// regions stay on one version.
func (r *renderer) hold(next tree) []string {
	var locks []string
	envs := map[string]bool{}
	for _, p := range slices.Compact(slices.Sorted(func(yield func(string) bool) {
		for _, t := range []tree{r.old, next} {
			for p := range t {
				if !yield(p) {
					return
				}
			}
		}
	})) {
		before, was := r.old[p]
		after, is := next[p]
		lock := r.old.lockOver(p)
		if was == is && before == after || lock == "" {
			continue
		}
		env := environmentOf(p)
		envs[env] = true
		reason := strings.TrimRight(strings.ReplaceAll(r.old[lock], "\n", " "), " ")
		if line := fmt.Sprintf("%s held: locked at %s (%s)", env, lock, reason); !slices.Contains(locks, line) {
			locks = append(locks, line)
		}
	}
	held := func(p string) bool {
		env := environmentOf(p)
		part := strings.Split(p, "/")
		return envs[everything] || envs[env] && (part[1] != "_hub" || part[4] == r.service.namespace && part[5] == r.service.name)
	}
	maps.DeleteFunc(next, func(p, _ string) bool { return held(p) })
	for p, content := range r.old {
		if held(p) {
			next[p] = content
		}
	}
	return locks
}

// everything is the environment of what all of them share.
const everything = "everything"

func environmentOf(p string) string {
	part := strings.Split(p, "/")
	switch {
	case len(part) == 8 && part[1] == "_hub":
		return part[6]
	case len(part) < 4 || part[1] == "_hub":
		return everything
	}
	return part[2]
}

// save writes what changed, and commits it unless the folder is part of a larger repository.
func (r *renderer) save(ctx context.Context, next tree) error {
	if !r.Monorepo {
		if err := InitGitOps(ctx, r.Options); err != nil {
			return err
		}
	}
	for p, content := range next {
		if before, ok := r.old[p]; !ok || before != content {
			if err := writeFile(filepath.Join(r.GitOpsDir, p), content); err != nil {
				return err
			}
		}
	}
	for p := range r.old {
		if _, ok := next[p]; !ok {
			if err := r.remove(p); err != nil {
				return err
			}
		}
	}
	if r.Monorepo || r.NoCommit {
		return nil
	}
	return CommitGitOps(ctx, r.Options, fmt.Sprintf("render %s/%s (platform %s)", r.service.repository, r.service.name, r.commit))
}

// remove deletes a file, and the folders it leaves empty.
func (r *renderer) remove(p string) error {
	if err := os.Remove(filepath.Join(r.GitOpsDir, p)); err != nil {
		return err
	}
	for dir := path.Dir(p); dir != "."; dir = path.Dir(dir) {
		if left, err := os.ReadDir(filepath.Join(r.GitOpsDir, dir)); err != nil || len(left) > 0 {
			return err
		}
		if err := os.Remove(filepath.Join(r.GitOpsDir, dir)); err != nil {
			return err
		}
	}
	return nil
}

// The bot is the only one who may commit to the GitOps repository (platform/render/shared.sh).
const (
	BotName  = "stonekey-bot"
	BotEmail = "stonekey-bot@stonekey.local"
)

// InitGitOps makes the local GitOps repository if there is none.
func InitGitOps(ctx context.Context, o Options) error {
	if exists(filepath.Join(o.GitOpsDir, ".git")) {
		return nil
	}
	init := exec.CommandContext(ctx, filepath.Join(o.Root, "local", "scripts", "gitops-init.sh"))
	init.Env = append(os.Environ(), "GITOPS_DIR="+o.GitOpsDir)
	init.Stderr = o.Stderr
	if err := init.Run(); err != nil {
		return fmt.Errorf("make the GitOps repository: %w", err)
	}
	return nil
}

// CommitGitOps commits all that changed there, as the bot.
func CommitGitOps(ctx context.Context, o Options, message string) error {
	if _, err := Git(ctx, o.GitOpsDir, "add", "-A"); err != nil {
		return err
	}
	_, err := Git(ctx, o.GitOpsDir, "diff", "--cached", "--quiet")
	if err == nil {
		fmt.Fprintln(o.Stdout, "gitops: no changes")
		return nil
	}
	if exit := new(exec.ExitError); !errors.As(err, &exit) || exit.ExitCode() != 1 {
		return err
	}
	if _, err := Git(ctx, o.GitOpsDir, "-c", "user.name="+BotName, "-c", "user.email="+BotEmail, "commit", "-q", "-m", message); err != nil {
		return err
	}
	commit, err := Git(ctx, o.GitOpsDir, "rev-parse", "--short", "HEAD")
	if err != nil {
		return err
	}
	fmt.Fprintf(o.Stdout, "gitops: committed %s - %s\n", strings.TrimSpace(commit), message)
	return nil
}
