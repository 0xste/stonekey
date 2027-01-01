// Package deliver brings a tenant's rendered files to the repository that says what runs on the clusters (docs/platform/github-delivery.md).
package deliver

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"go.yaml.in/yaml/v3"

	"stonekey.xyz/cli/internal/render"
)

// Delivery is for one tenant repository.
type Delivery struct {
	render.Options        // GitOpsDir is a checkout of the deploy repository
	RunURL         string // for the commit message
	HubContext     string // of kubectl, for Argo CD (default: the current one)
	HealthyTimeout time.Duration
	HealthyEvery   time.Duration

	platform   string // the platform's own repository
	remote     string // the deploy repository's own name on GitHub
	repository string // of the tenant, in lower case
	namespace  string
	clusters   []cluster
}

// cluster is a row of the inventory, as far as a delivery needs it.
type cluster struct {
	Name     string `yaml:"cluster"`
	Provider string
	Role     string
	Env      string
	Region   string
	Hub      string
}

// New reads what a delivery needs, and clones the deploy repository if there is no checkout of it.
func New(ctx context.Context, o render.Options) (*Delivery, error) {
	if o.Repository == "" {
		return nil, errors.New("set REPOSITORY to <org>/<repo>")
	}
	ours, err := render.PlatformRepository(o.Root)
	if err != nil {
		return nil, err
	}
	// shortcut: a renamed repository is refused by copy. Look the first name up by ID when tenants are other repositories.
	d := &Delivery{Options: o, platform: ours, remote: ours + "-deploy", repository: strings.ToLower(o.Repository)}
	d.namespace = render.NamespaceOf(d.repository)
	d.GitOpsURL = "https://github.com/" + d.remote // where a hub reads what we write
	text, err := os.ReadFile(o.Inventory)
	if err != nil {
		return nil, err
	}
	var inventory struct{ Clusters []cluster }
	if err := yaml.Unmarshal(text, &inventory); err != nil {
		return nil, fmt.Errorf("%s: %w", o.Inventory, err)
	}
	d.clusters = inventory.Clusters
	if d.GitOpsDir, err = filepath.Abs(d.GitOpsDir); err != nil {
		return nil, err
	}
	if _, err := os.Stat(filepath.Join(d.GitOpsDir, ".git")); errors.Is(err, os.ErrNotExist) {
		// shortcut: without a key, so only if it is public. A private one needs the App installed on it, and its token here.
		clone := exec.CommandContext(ctx, "git", "clone", "-q", d.GitOpsURL, d.GitOpsDir)
		clone.Stderr = o.Stderr
		if err := clone.Run(); err != nil {
			return nil, fmt.Errorf("clone %s: %w", d.remote, err)
		}
	} else if err != nil {
		return nil, err
	}
	return d, nil
}

// git runs git in the deploy repository.
func (d *Delivery) git(ctx context.Context, args ...string) (string, error) {
	var stderr bytes.Buffer
	c := exec.CommandContext(ctx, "git", append([]string{"-C", d.GitOpsDir}, args...)...)
	c.Stderr = &stderr
	out, err := c.Output()
	if err != nil {
		return "", fmt.Errorf("git: %w: %s", err, strings.TrimSpace(stderr.String()))
	}
	return string(out), nil
}

// newest goes to the newest commit of the deploy repository.
func (d *Delivery) newest(ctx context.Context) error {
	if _, err := d.git(ctx, "fetch", "-q", "origin", "main"); err != nil {
		return err
	}
	_, err := d.git(ctx, "checkout", "-q", "--detach", "FETCH_HEAD")
	return err
}

// Copy delivers a patch to everything but production.
func (d *Delivery) Copy(ctx context.Context, patch string) error { return d.copy(ctx, patch, "") }

// copy refuses anything but this tenant's own files, outside production or in one region of it, and pushes the rest.
func (d *Delivery) copy(ctx context.Context, patch, region string) error {
	patch, err := filepath.Abs(patch)
	if err != nil {
		return err
	}
	info, err := os.Stat(patch)
	if err != nil {
		return err
	}
	if info.Size() == 0 {
		return d.finish(patch, "nothing changed")
	}
	to := ""
	if region != "" {
		to = " to production in " + region
	}
	message := fmt.Sprintf("chore: deploy %s%s\n\nSource: %s@%s\nChecks: passed", d.repository, to, d.repository, d.SourceSHA)
	if d.RunURL != "" {
		message += " (" + d.RunURL + ")"
	}
	// It can move before the push: start again from its newest commit, never force.
	for range 5 {
		if err = d.newest(ctx); err != nil {
			return err
		}
		if _, err := d.git(ctx, "apply", "--index", "--whitespace=nowarn", patch); err != nil {
			return fmt.Errorf("it changed since the render; run the delivery again: %w", err)
		}
		if err := d.allowed(ctx, region); err != nil {
			return err
		}
		if _, err := d.git(ctx, "-c", "user.name="+render.BotName, "-c", "user.email="+render.BotEmail, "commit", "-q", "-m", message); err != nil {
			return err
		}
		if _, err = d.git(ctx, "push", "-q", "origin", "HEAD:refs/heads/main"); err == nil {
			return d.finish(patch, fmt.Sprintf("deployed %s@%s%s", d.repository, d.SourceSHA, to))
		}
	}
	return fmt.Errorf("could not push to %s: %w", d.remote, err)
}

// finish fails if a LOCK held part of the delivery, now that the rest is deployed.
func (d *Delivery) finish(patch, message string) error {
	fmt.Fprintln(d.Stdout, message)
	held, err := os.ReadFile(patch + ".held")
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	if text := strings.TrimSpace(string(held)); text != "" {
		return errors.New(text)
	}
	return nil
}
