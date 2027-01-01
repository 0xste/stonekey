// Package check says whether a service may be deployed (docs/platform/tenant-delivery.md).
package check

import (
	"bytes"
	"cmp"
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"iter"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"go.yaml.in/yaml/v3"

	"stonekey.xyz/cli/internal/render"
)

const maxFile = 64 << 10

// Run checks the service in o.ServiceDir. Everything after the first step works on a copy of exactly the files that passed it.
func Run(ctx context.Context, o render.Options) error {
	work, err := os.MkdirTemp("", "stonekey-check-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(work)
	name := filepath.Base(o.ServiceDir)
	if o.Repository == "" {
		o.Repository = render.Origin(ctx, o.ServiceDir) // the copy has none
	}
	repo := filepath.Join(work, "repo")
	service := filepath.Join(repo, ".stonekey", name)
	if err := copyInput(o.ServiceDir, service); err != nil {
		return err
	}

	// The platform's own settings, and no exceptions made by the tenant.
	scan := exec.CommandContext(ctx, "gitleaks", "dir", "repo", "--config", filepath.Join(o.Root, ".gitleaks.toml"), "--ignore-gitleaks-allow", "--redact", "--verbose", "--no-banner")
	scan.Dir, scan.Stdout, scan.Stderr = work, o.Stdout, o.Stderr
	if err := failed(scan.Run(), "secret found in the values or claims (above); remove it and replace the credential"); err != nil {
		return err
	}

	o.ServiceDir, o.GitOpsDir, o.Monorepo = service, filepath.Join(work, "out"), true
	if err := render.Run(ctx, o); err != nil {
		return err
	}
	out, err := readOutput(o.GitOpsDir)
	if err != nil {
		return err
	}
	if err := out.check(); err != nil {
		return err
	}

	version, err := kubernetes(o.Root)
	if err != nil {
		return err
	}
	// Skipped kinds have no published schema. The cache keeps a failed download from failing the check.
	cache := filepath.Join(o.Root, "build", ".kubeconform-cache")
	if err := os.MkdirAll(cache, 0o755); err != nil {
		return err
	}
	if err := conform(ctx, o, out.workloads, "the rendered manifests failed the Kubernetes schema check (above)",
		"-strict", "-skip", "HTTPRoute,DNSEndpoint,BackendTrafficPolicy", "-cache", cache, "-kubernetes-version", version); err != nil {
		return err
	}
	if len(out.claims) > 0 {
		schemas := filepath.Join(work, "schemas")
		if err := writeSchemas(o.Root, schemas); err != nil {
			return err
		}
		if err := conform(ctx, o, out.claims, "a claim doesn't match its API (above)",
			"-schema-location", schemas+"/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json"); err != nil {
			return err
		}
	}
	_, err = fmt.Fprintln(o.Stdout, "valid: nothing was deployed")
	return err
}

var exactVersion = regexp.MustCompile(`^[0-9]+\.[0-9]+\.[0-9]+$`)

// kubernetes is the version we run, whose schemas the manifests have to match.
func kubernetes(root string) (string, error) {
	file := filepath.Join(root, "platform", "inventory", "platform.yaml")
	text, err := os.ReadFile(file)
	if err != nil {
		return "", err
	}
	var about struct{ Kubernetes string }
	if err := yaml.Unmarshal(text, &about); err != nil {
		return "", fmt.Errorf("%s: %w", file, err)
	}
	if !exactVersion.MatchString(about.Kubernetes) {
		return "", fmt.Errorf("%s: kubernetes '%s' must be an exact version, like 1.35.8", file, about.Kubernetes)
	}
	return about.Kubernetes, nil
}

// copyInput copies a service's folder, and refuses anything but small, regular .yaml files.
func copyInput(from, to string) error {
	if info, err := os.Lstat(filepath.Clean(from)); err != nil {
		return err
	} else if !info.IsDir() {
		return fmt.Errorf("%s has to be a folder, and can't be a symlink", from)
	}
	dir, err := filepath.Abs(from)
	if err != nil {
		return err
	}
	if filepath.Base(filepath.Dir(dir)) != ".stonekey" {
		return fmt.Errorf("%s: a service is a folder in .stonekey/", from)
	}
	files := 0
	err = filepath.WalkDir(from, func(file string, e fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		in, err := filepath.Rel(from, file)
		if err != nil {
			return err
		}
		if e.IsDir() {
			return os.MkdirAll(filepath.Join(to, in), 0o755)
		}
		info, err := e.Info()
		if err != nil {
			return err
		}
		if !info.Mode().IsRegular() || filepath.Ext(file) != ".yaml" || info.Size() > maxFile {
			return fmt.Errorf("only regular .yaml files up to 64 KB are allowed: %q", in)
		}
		files++
		content, err := os.ReadFile(file)
		if err != nil {
			return err
		}
		return os.WriteFile(filepath.Join(to, in), content, 0o644)
	})
	if err == nil && files == 0 {
		err = fmt.Errorf("%s/ is empty; removing a service is a request to the platform", filepath.Base(dir))
	}
	return err
}

// output is what the render wrote, by path.
type output struct {
	namespace         string
	workloads, claims []string
}

func readOutput(dir string) (output, error) {
	var o output
	glob := func(pattern string) []string {
		found, _ := filepath.Glob(filepath.Join(dir, "clusters", pattern)) // the pattern is ours
		return found
	}
	o.workloads = glob("*/*/*/*/*/*/*/workload.yaml")
	o.claims = glob("*/*/*/*/*/*/*/claims/*.yaml")
	tenants := glob("_hub/*/tenants/*/_tenant.yaml")
	if len(tenants) == 0 || len(o.workloads) == 0 {
		return o, errors.New("nothing was rendered")
	}
	o.namespace = filepath.Base(filepath.Dir(tenants[0]))
	return o, nil
}

var digest = regexp.MustCompile(`@sha256:[a-f0-9]{64}$`)

// check refuses objects outside the tenant's namespace, and images by tag only, which the clusters refuse: then nothing starts.
func (o output) check() error {
	other, loose := map[string]bool{}, map[string]bool{}
	for _, file := range slices.Concat(o.workloads, o.claims) {
		docs, err := Documents(file)
		if err != nil {
			return err
		}
		for _, d := range docs {
			var object struct {
				Kind     string
				Metadata struct{ Namespace string }
			}
			if err := d.Decode(&object); err != nil {
				return fmt.Errorf("%s: %w", file, err)
			}
			if ns := object.Metadata.Namespace; ns != o.namespace {
				other[object.Kind+" in namespace "+cmp.Or(ns, "(none)")] = true
			}
			if slices.Contains(o.workloads, file) {
				for image := range images(d) {
					if !digest.MatchString(image) {
						loose[image] = true
					}
				}
			}
		}
	}
	if len(other) > 0 {
		return fmt.Errorf("objects outside namespace %s: %s", o.namespace, strings.Join(slices.Sorted(maps.Keys(other)), ", "))
	}
	if len(loose) > 0 {
		return fmt.Errorf("needs a digest (image.digest, from the summary of your build): %s", strings.Join(slices.Sorted(maps.Keys(loose)), " "))
	}
	return nil
}

// Documents are the objects in a file, without the empty ones.
func Documents(file string) ([]*yaml.Node, error) {
	text, err := os.ReadFile(file)
	if err != nil {
		return nil, err
	}
	var docs []*yaml.Node
	d := yaml.NewDecoder(bytes.NewReader(text))
	for {
		var n yaml.Node
		if err := d.Decode(&n); errors.Is(err, io.EOF) {
			return docs, nil
		} else if err != nil {
			return nil, fmt.Errorf("%s: %w", file, err)
		}
		if n.Content[0].Tag != "!!null" {
			docs = append(docs, n.Content[0])
		}
	}
}

// Images lists the images in a file of manifests.
func Images(file string) ([]string, error) {
	docs, err := Documents(file)
	var all []string
	for _, d := range docs {
		all = slices.AppendSeq(all, images(d))
	}
	return all, err
}

// images yields the text under every key "image", however deep.
func images(n *yaml.Node) iter.Seq[string] {
	return func(yield func(string) bool) { walk(n, yield) }
}

func walk(n *yaml.Node, yield func(string) bool) bool {
	for i, c := range n.Content {
		if n.Kind == yaml.MappingNode && i%2 == 1 && n.Content[i-1].Value == "image" && c.Kind == yaml.ScalarNode && !yield(c.Value) {
			return false
		}
		if !walk(c, yield) {
			return false
		}
	}
	return true
}

func conform(ctx context.Context, o render.Options, files []string, message string, args ...string) error {
	c := exec.CommandContext(ctx, "kubeconform", append(append(args, "-summary"), files...)...)
	c.Stdout, c.Stderr = o.Stdout, o.Stderr
	return failed(c.Run(), message)
}

// failed gives a program's "no" our message. Not being able to run it is another error.
func failed(err error, message string) error {
	if exit := new(exec.ExitError); errors.As(err, &exit) && exit.Exited() {
		return errors.New(message)
	}
	return err
}
