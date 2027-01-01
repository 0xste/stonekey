package render

import (
	"errors"
	"fmt"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strings"
)

// placement is where a service runs (docs/platform/where-a-service-runs.md).
type placement struct {
	providers []string // rendered now
	targets   []target
	mayRun    func(provider, env string) bool // what the service asks for, rendered now or not
}

// target is one cluster to render the service for.
type target struct {
	cluster
	placed []string // the regions of the service in this environment
	unlock string   // why it isn't global, if so
}

func (t target) mode() string {
	if t.unlock != "" {
		return "regional"
	}
	return "global"
}

// dir is the cluster's folder.
func (t target) dir() string { return path.Join("clusters", t.Provider, t.Env, t.Region, t.Name) }

func (r *renderer) place() (*placement, error) {
	providers, envs, err := r.asked()
	if err != nil {
		return nil, err
	}
	p := &placement{mayRun: func(provider, env string) bool {
		return slices.Contains(providers, provider) && slices.Contains(envs, env)
	}}
	wanted := r.Providers
	if len(wanted) == 0 {
		wanted = r.platform.providers()
	}
	for _, name := range wanted {
		if slices.Contains(providers, name) {
			p.providers = append(p.providers, name)
		}
	}
	folders, err := subfolders(r.ServiceDir)
	if err != nil {
		return nil, err
	}
	for _, name := range folders {
		if !slices.Contains(r.platform.envNames(), name) {
			return nil, fmt.Errorf(".stonekey/%s/%s: unknown environment (registry: %s)", r.service.name, name, strings.Join(r.platform.envNames(), " "))
		}
	}
	for _, env := range r.platform.envs {
		if !slices.Contains(envs, env.name) {
			continue
		}
		targets, err := r.placeIn(env, p.providers)
		if err != nil {
			return nil, err
		}
		p.targets = append(p.targets, targets...)
	}
	if len(p.providers) > 0 && len(p.targets) == 0 {
		return nil, errors.New("nothing to render")
	}
	return p, nil
}

// asked returns the providers the service lists and the environments it has a folder for. A folder with an empty values.yaml is enough.
// shortcut: without a list it runs everywhere, until every service has one. Then make it mandatory.
func (r *renderer) asked() (providers, envs []string, err error) {
	known, names := r.platform.providers(), r.platform.envNames()
	for _, f := range r.valueFiles(names...) {
		v, err := mergeFiles([]string{f})
		if err != nil {
			return nil, nil, err
		}
		if _, ok := child(v, "placement")["providers"]; ok {
			return nil, nil, fmt.Errorf("%s: providers can only be listed in .stonekey/%s/values.yaml", r.rel(f), r.service.name)
		}
	}
	base, err := mergeFiles(r.valueFiles("."))
	if err != nil {
		return nil, nil, err
	}
	listed, ok := child(base, "placement")["providers"]
	if !ok {
		return known, names, nil
	}
	providers = list(listed)
	if len(providers) == 0 {
		return nil, nil, fmt.Errorf(`placement.providers is empty. Use "*", or some of: %s`, strings.Join(known, " "))
	}
	folders, err := subfolders(r.ServiceDir)
	if err != nil {
		return nil, nil, err
	}
	for _, name := range names {
		if slices.Contains(folders, name) {
			envs = append(envs, name)
		}
	}
	if len(envs) == 0 {
		return nil, nil, fmt.Errorf("no environment to run in. Add .stonekey/%s/<environment>/values.yaml, which may be empty, for some of: %s", r.service.name, strings.Join(names, " "))
	}
	if slices.Contains(envs, "production") && slices.Contains(names, "acceptance") && !slices.Contains(envs, "acceptance") {
		return nil, nil, fmt.Errorf(".stonekey/%s/production needs .stonekey/%[1]s/acceptance too, a version has to be healthy there first", r.service.name)
	}
	if slices.Contains(providers, "*") {
		return known, envs, nil
	}
	for _, name := range providers {
		if !slices.Contains(known, name) {
			return nil, nil, fmt.Errorf("placement.providers: '%s' isn't one of: %s", name, strings.Join(known, " "))
		}
	}
	if !slices.Contains(providers, "kind") {
		return nil, nil, errors.New("placement.providers: kind has to be one of them, so the service can be tried on a laptop")
	}
	for _, env := range envs {
		without := slices.DeleteFunc(slices.Clone(providers), func(p string) bool {
			return slices.ContainsFunc(r.hosts(), func(c cluster) bool { return c.Provider == p && c.Env == env })
		})
		if len(without) == len(providers) {
			return nil, nil, fmt.Errorf("%s: no cluster of %s hosts %s", env, strings.Join(providers, " "), r.service.repository)
		}
		for _, p := range without {
			fmt.Fprintf(r.Stderr, "skipped: %s, %s: there is no %s cluster\n", r.service.name, env, p)
		}
	}
	return providers, envs, nil
}

// hosts are the clusters that take this service's repository.
func (r *renderer) hosts() []cluster {
	return slices.DeleteFunc(r.platform.workloads(), func(c cluster) bool { return !c.hosts(r.service.repository) })
}

// placeIn finds the clusters for one environment. Every placement mistake fails here.
func (r *renderer) placeIn(env environment, providers []string) ([]target, error) {
	dir := filepath.Join(r.ServiceDir, env.name)
	values, err := mergeFiles(r.valueFiles(".", env.name))
	if err != nil {
		return nil, err
	}
	asked := child(values, "placement")
	placed, unlock := list(asked["regions"]), text(asked["regionalUnlock"])
	switch {
	case asked["regions"] == nil || slices.Equal(placed, []string{"global"}):
		placed, unlock = env.Regions, ""
	case slices.Contains(placed, "global"):
		return nil, fmt.Errorf("%s: placement.regions mixes 'global' with explicit regions", env.name)
	case unlock == "":
		return nil, fmt.Errorf(`%s: placement.regions=[%s] needs placement.regionalUnlock: "<reason>" (global is the default)`, env.name, strings.Join(placed, ","))
	}
	for _, name := range placed {
		if !slices.Contains(env.Regions, name) {
			return nil, fmt.Errorf("%s: region '%s' is not in the registry for %[1]s (%[3]s)", env.name, name, strings.Join(env.Regions, " "))
		}
	}
	folders, err := subfolders(dir)
	if err != nil {
		return nil, err
	}
	for _, name := range folders {
		file := filepath.Join(dir, name, "values.yaml")
		if !slices.Contains(placed, name) {
			return nil, fmt.Errorf(".stonekey/%s/%s/%s: overrides for a region this service isn't placed in (%s)", r.service.name, env.name, name, strings.Join(placed, " "))
		}
		if !exists(file) {
			continue
		}
		v, err := mergeFiles([]string{file})
		if err != nil {
			return nil, err
		}
		if v["placement"] != nil {
			return nil, fmt.Errorf("%s: placement can only be set for the whole service or an environment", r.rel(file))
		}
	}
	var targets []target
	for _, name := range placed {
		// Checked against every provider, not only those rendered now. So rendering only kind still fails on a region that
		// nothing can host, but skips an environment that only real providers have.
		here := slices.DeleteFunc(r.hosts(), func(c cluster) bool { return c.Env != env.name || c.Region != name })
		if len(here) == 0 {
			return nil, fmt.Errorf("%s/%s: no cluster in any provider hosts %s (see tenants in the inventory)", env.name, name, r.service.repository)
		}
		for _, p := range providers {
			i := slices.IndexFunc(here, func(c cluster) bool { return c.Provider == p })
			if i < 0 {
				fmt.Fprintf(r.Stderr, "note: %s: no %[1]s cluster in %[2]s/%[3]s hosts %[4]s\n", p, env.name, name, r.service.repository)
				continue
			}
			targets = append(targets, target{cluster: here[i], placed: placed, unlock: unlock})
		}
	}
	return targets, nil
}

// subfolders of a folder, which may not exist. Not the one with claims.
func subfolders(dir string) ([]string, error) {
	entries, err := os.ReadDir(dir)
	if os.IsNotExist(err) {
		return nil, nil
	}
	var names []string
	for _, e := range entries {
		if e.IsDir() && e.Name() != "claims" {
			names = append(names, e.Name())
		}
	}
	return names, err
}
