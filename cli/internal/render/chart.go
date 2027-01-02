package render

import (
	"archive/tar"
	"context"
	"errors"
	"fmt"
	"io"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
)

// chart is the one a service uses on a cluster.
type chart struct {
	name, version string
	dir           string
	source        string // for RENDER_INFO
}

var chartName = regexp.MustCompile(`^[a-z][a-z0-9-]*$`)

// pickChart finds the chart the service asks for. Approved is what has a folder in charts/, in its version there or the one before,
// which is the newest tag <chart>-v<version>.*.
func (r *renderer) pickChart(ctx context.Context, t target) (chart, error) {
	c, want := chart{name: "workload"}, ""
	for _, f := range r.valueFiles(t.overlays()...) {
		var v struct {
			Chart *struct{ Name, Version string }
		}
		if err := ReadYAML(f, &v); err != nil {
			in, _ := filepath.Rel(r.ServiceDir, f)
			return c, fmt.Errorf(`%s: chart must be { name: workload, version: "0.2" }: %w`, in, err)
		}
		if v.Chart != nil && v.Chart.Name != "" {
			c.name = v.Chart.Name
		}
		if v.Chart != nil && v.Chart.Version != "" {
			want = v.Chart.Version
		}
	}
	current := filepath.Join(r.Root, "charts", c.name)
	// Before the name is used in a path.
	if !chartName.MatchString(c.name) || !exists(filepath.Join(current, "Chart.yaml")) {
		approved, err := subfolders(filepath.Join(r.Root, "charts"))
		if err != nil {
			return c, err
		}
		return c, fmt.Errorf("chart '%s' isn't approved. Use one of: %s", c.name, strings.Join(approved, " "))
	}
	c.dir = current
	if r.ChartDir != "" {
		dir, err := filepath.Abs(r.ChartDir)
		if err != nil {
			return c, err
		}
		c.dir = dir
	}
	c.source = r.rel(c.dir)
	version, err := chartVersion(current)
	if err != nil {
		return c, err
	}
	now := minor(version)
	if want != "" && want != now {
		tag, err := r.previousChart(ctx, c.name, now)
		if err != nil {
			return c, err
		}
		before := minor(strings.TrimPrefix(tag, c.name+"-v"))
		if tag == "" || want != before {
			also := ""
			if tag != "" {
				also = fmt.Sprintf(`, or "%s" for now`, before)
			}
			return c, fmt.Errorf(`chart %s "%s" isn't supported. Use "%s"%s`, c.name, want, now, also)
		}
		if c.dir, err = r.unpackChart(ctx, c.name, tag); err != nil {
			return c, err
		}
		c.source = "tag " + tag
	}
	c.version, err = chartVersion(c.dir)
	return c, err
}

// previousChart returns the newest tag of the chart that isn't of the current version.
func (r *renderer) previousChart(ctx context.Context, name, now string) (string, error) {
	tags, err := r.git(ctx, "tag", "-l", name+"-v*", "--sort=-v:refname")
	if err != nil {
		return "", err
	}
	for _, tag := range strings.Fields(tags) {
		if !strings.HasPrefix(tag, name+"-v"+now+".") {
			return tag, nil
		}
	}
	return "", nil
}

// unpackChart writes the chart as it is in a tag to a folder of our own.
func (r *renderer) unpackChart(ctx context.Context, name, tag string) (string, error) {
	if dir, ok := r.charts[tag]; ok {
		return dir, nil
	}
	archive, err := r.git(ctx, "archive", "--format=tar", tag, "charts/"+name)
	if err != nil {
		return "", err
	}
	to := filepath.Join(r.work, tag)
	for t := tar.NewReader(strings.NewReader(archive)); ; {
		h, err := t.Next()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return "", err
		}
		if h.Typeflag != tar.TypeReg {
			continue
		}
		if !filepath.IsLocal(h.Name) {
			return "", fmt.Errorf("%s: %s is outside the chart", tag, h.Name)
		}
		content, err := io.ReadAll(t)
		if err != nil {
			return "", err
		}
		if err := writeFile(filepath.Join(to, h.Name), string(content)); err != nil {
			return "", err
		}
	}
	r.charts[tag] = filepath.Join(to, "charts", name)
	return r.charts[tag], nil
}

// identity writes the last layer of values, which the platform sets, so a tenant can't pretend to be somewhere or someone else.
// Every object, hostname and ServiceAccount is named after the service, as services in one repository share a namespace.
func (r *renderer) identity(t target, c chart, claims []claimFile) (string, error) {
	registry, err := r.registry(t, c)
	if err != nil {
		return "", err
	}
	secrets, pod := claimed(claims, "Secret"), object{}
	for _, name := range claimed(claims, "Postgres") {
		secrets = append(secrets, name+"-postgres") // its certificate
		// Postgres' tools refuse a key that everyone in the pod can read. The driver makes it root's, and the service reads it by this group.
		pod["supplementalGroups"] = []int{0}
	}
	p, here := r.platform, r.platform.regions[t.Region]
	env := p.envs[slices.IndexFunc(p.envs, func(e environment) bool { return e.name == t.Env })]
	values, err := encode(object{
		"fullnameOverride":   r.service.name,
		"serviceAccount":     object{"create": true, "name": r.service.name},
		"podSecurityContext": pod,
		"dns":                object{"target": t.DNSTarget},
		"global": object{
			"env":            t.Env,
			"region":         t.Region,
			"providerRegion": here.Providers[t.Provider],
			"regions":        t.placed,
			"placementMode":  t.mode(),
			"regionalUnlock": t.unlock,
			"domain":         env.Domain[t.Provider],
			"imageRegistry":  registry,
			"secrets":        secrets,
			"geo": object{
				"continents": orEmpty(here.Continents),
				"default":    p.fallback == t.Region,
				"failover":   orEmpty(here.Failover),
			},
		},
	})
	if err != nil {
		return "", err
	}
	file := filepath.Join(r.work, "identity-"+t.Name+".yaml")
	return file, writeFile(file, values)
}

func orEmpty(l []string) []string {
	if l == nil {
		return []string{}
	}
	return l
}

// registry is where the cluster gets its images.
func (r *renderer) registry(t target, c chart) (string, error) {
	// Without this machine's own images, as on GitHub, a KIND cluster gets what our build put in GitHub's registry.
	if t.Provider == "kind" && r.laptop == "" {
		owner, _, _ := strings.Cut(r.platform.repository, "/")
		return "ghcr.io/" + strings.ToLower(owner), nil
	}
	for _, f := range []string{filepath.Join(r.TargetsDir, t.Target+".yaml"), filepath.Join(c.dir, "values.yaml")} {
		v, err := MergeFiles([]string{f})
		if err != nil {
			return "", err
		}
		if registry := text(child(v, "global")["imageRegistry"]); registry != "" {
			return registry, nil
		}
	}
	return "", nil
}

// template runs Helm.
func (r *renderer) template(ctx context.Context, t target, c chart, layers []string) (string, error) {
	args := []string{"template", r.service.name, c.dir, "--namespace", r.service.namespace}
	for _, f := range layers {
		args = append(args, "-f", f)
	}
	cmd := exec.CommandContext(ctx, "helm", args...)
	cmd.Stderr = r.Stderr
	out, err := cmd.Output()
	if err != nil {
		return "", fmt.Errorf("helm template failed for %s/%s/%s/%s: %w", t.Provider, t.Env, t.Region, t.Name, err)
	}
	return string(out), nil
}

// git runs git in the platform's checkout.
func (r *renderer) git(ctx context.Context, args ...string) (string, error) {
	return Git(ctx, r.Root, args...)
}

// platformCommit says which version of the platform renders.
func (r *renderer) platformCommit(ctx context.Context) string {
	commit, err := r.git(ctx, "rev-parse", "--short", "HEAD")
	if err != nil {
		return "unknown" // not a checkout, as in some tests
	}
	commit = strings.TrimSpace(commit)
	if changed, err := r.git(ctx, "status", "--porcelain", "--", "charts", "platform"); err != nil || changed != "" {
		commit += "+dirty"
	}
	return commit
}

func chartVersion(dir string) (string, error) {
	var c struct{ Version string }
	err := ReadYAML(filepath.Join(dir, "Chart.yaml"), &c)
	return c.Version, err
}

// minor cuts the last part off a version: 0.2.1 is 0.2.
func minor(version string) string {
	if i := strings.LastIndex(version, "."); i >= 0 {
		return version[:i]
	}
	return version
}
