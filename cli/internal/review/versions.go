package review

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"go.yaml.in/yaml/v3"

	"stonekey.xyz/cli/internal/check"
	"stonekey.xyz/cli/internal/render"
)

// versions are the Kubernetes versions a service has to be valid on.
type versions struct {
	runs, next string
	own        map[string]string // of clusters that run another one
}

// problem is what a version of Kubernetes refuses.
type problem struct{ version, text string }

var exact = regexp.MustCompile(`^[0-9]+\.[0-9]+\.[0-9]+$`)

func readVersions(o render.Options) (versions, error) {
	var about struct {
		Kubernetes string
		Next       string `yaml:"nextKubernetes"`
	}
	var inventory struct {
		Clusters []struct{ Cluster, Kubernetes string }
	}
	for file, into := range map[string]any{filepath.Join(o.Root, "platform", "inventory", "platform.yaml"): &about, o.Inventory: &inventory} {
		text, err := os.ReadFile(file)
		if err != nil {
			return versions{}, err
		}
		if err := yaml.Unmarshal(text, into); err != nil {
			return versions{}, fmt.Errorf("%s: %w", file, err)
		}
	}
	v := versions{runs: about.Kubernetes, next: about.Next, own: map[string]string{}}
	for _, c := range inventory.Clusters {
		if c.Kubernetes != "" {
			v.own[c.Cluster] = c.Kubernetes
		}
	}
	for _, one := range slices.Concat([]string{v.runs, v.next}, slices.Sorted(maps.Values(v.own))) {
		if !exact.MatchString(one) {
			return v, fmt.Errorf("platform/inventory: kubernetes and nextKubernetes must be exact versions, like 1.35.8, and not '%s'", one)
		}
	}
	return v, nil
}

// problems says what the clusters refuse now, and what they would on the next version.
func (v versions) problems(ctx context.Context, root, dir string) (now, next *problem, err error) {
	all, err := filepath.Glob(filepath.Join(dir, "clusters", "*", "*", "*", "*", "*", "*", "*", "workload.yaml"))
	if err != nil || len(all) == 0 {
		return nil, nil, err
	}
	files := map[string][]string{}
	for _, f := range all {
		in, err := filepath.Rel(filepath.Join(dir, "clusters"), f)
		if err != nil {
			return nil, nil, err
		}
		version := v.runs
		if own := v.own[strings.Split(in, string(filepath.Separator))[3]]; own != "" {
			version = own
		}
		files[version] = append(files[version], f)
	}
	for _, version := range slices.Sorted(maps.Keys(files)) {
		if now, err = conform(ctx, root, dir, version, files[version]); now != nil || err != nil {
			return now, nil, err
		}
	}
	next, err = conform(ctx, root, dir, v.next, all)
	return nil, next, err
}

// conform checks files against Kubernetes' own schemas.
func conform(ctx context.Context, root, dir, version string, files []string) (*problem, error) {
	skip, err := custom(files)
	if err != nil {
		return nil, err
	}
	cache := filepath.Join(root, "build", ".kubeconform-cache")
	if err := os.MkdirAll(cache, 0o755); err != nil {
		return nil, err
	}
	args := []string{"-strict", "-skip", strings.Join(skip, ","), "-cache", cache, "-kubernetes-version", version}
	out, err := exec.CommandContext(ctx, "kubeconform", append(args, files...)...).CombinedOutput()
	if err == nil {
		return nil, nil
	}
	if exit := new(exec.ExitError); !errors.As(err, &exit) || !exit.Exited() {
		return nil, err
	}
	text := strings.ReplaceAll(string(bytes.TrimSpace(out)), filepath.Join(dir, "clusters")+string(filepath.Separator), "")
	lines := slices.Compact(slices.Sorted(strings.Lines(text + "\n")))
	return &problem{version, strings.TrimSpace(strings.Join(lines[:min(len(lines), 5)], ""))}, nil
}

// custom lists the kinds that aren't Kubernetes' own, which have no published schema. Its own groups have no dot, or end in .k8s.io. The
// Gateway API and external-dns do too, but are installed separately. Never use -ignore-missing-schemas for this: then a removed API passes.
func custom(files []string) ([]string, error) {
	found := map[string]bool{}
	for _, f := range files {
		docs, err := check.Documents(f)
		if err != nil {
			return nil, err
		}
		for _, d := range docs {
			var o struct {
				APIVersion string `yaml:"apiVersion"`
				Kind       string
			}
			if err := d.Decode(&o); err != nil {
				return nil, fmt.Errorf("%s: %w", f, err)
			}
			group, _, ok := strings.Cut(o.APIVersion, "/")
			separate := group == "gateway.networking.k8s.io" || group == "externaldns.k8s.io"
			if ok && strings.Contains(group, ".") && (separate || !strings.HasSuffix(group, ".k8s.io")) {
				found[o.APIVersion+"/"+o.Kind] = true
			}
		}
	}
	return slices.Sorted(maps.Keys(found)), nil
}
