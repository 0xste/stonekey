package deliver

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

var serviceName = regexp.MustCompile(`^[a-z0-9-]+$`)

// Rollout delivers to production, one region after another, each once the one before is healthy. It stops at the first that isn't, and rolls
// nothing back.
func (d *Delivery) Rollout(ctx context.Context, patch string) error {
	refused, err := os.ReadFile(patch + ".refused")
	if err == nil && len(refused) > 0 {
		fmt.Fprint(d.Stderr, string(refused))
		return errors.New("nothing goes to production (above)")
	}
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	name, err := os.ReadFile(patch + ".service")
	if err != nil {
		return err
	}
	service := strings.TrimSpace(string(name))
	if !serviceName.MatchString(service) {
		return fmt.Errorf("not a service: '%s'", service)
	}
	var changed []string
	for _, region := range d.regions() {
		info, err := os.Stat(patch + "." + region)
		if errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("no patch for %s; run the delivery again", region)
		}
		if err != nil {
			return err
		}
		if info.Size() > 0 {
			changed = append(changed, region)
		}
	}
	if len(changed) == 0 {
		fmt.Fprintln(d.Stdout, "nothing changed in production")
		return nil
	}
	if err := d.newest(ctx); err != nil {
		return err
	}
	if err := d.wait(ctx, service, "acceptance", ""); err != nil {
		return err
	}
	for _, region := range changed {
		if err := d.copy(ctx, patch+"."+region, region); err != nil {
			return err
		}
		if err := d.wait(ctx, service, "production", region); err != nil {
			return err
		}
	}
	return nil
}

// wait until Argo CD is happy with the commit that is checked out.
func (d *Delivery) wait(ctx context.Context, service, env, region string) error {
	place := strings.TrimSuffix(env+"/"+region, "/")
	commit, err := d.git(ctx, "rev-parse", "HEAD")
	if err != nil {
		return err
	}
	for deadline := time.Now().Add(d.HealthyTimeout); ; {
		why := d.unhappy(ctx, strings.TrimSpace(commit), service, env, region)
		if why == nil {
			fmt.Fprintln(d.Stdout, "healthy:", place)
			return nil
		}
		if !time.Now().Before(deadline) {
			return fmt.Errorf("stopped: %s is not healthy (%w)", place, why)
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(d.HealthyEvery):
		}
	}
}

// application is what Argo CD says of one.
type application struct {
	Metadata struct{ Labels map[string]string }
	Status   struct {
		Sync   struct{ Status, Revision string }
		Health struct{ Status string }
	}
}

// unhappy says what a service still waits for. Argo CD has to have this commit, or a newer one, and be happy with the service's setup,
// workload and claims on each cluster.
func (d *Delivery) unhappy(ctx context.Context, commit, service, env, region string) error {
	_, _ = d.git(ctx, "fetch", "-q", "origin", "main") // Argo CD can be ahead of us. Without it, we only wait longer
	args := []string{"--request-timeout=20s", "-n", "argocd", "get", "applications.argoproj.io", "-l", "stonekey.xyz/namespace=" + d.namespace, "-o", "json"}
	if d.HubContext != "" {
		args = append([]string{"--context", d.HubContext}, args...)
	}
	kubectl := exec.CommandContext(ctx, "kubectl", args...)
	kubectl.Stderr = d.Stderr
	out, err := kubectl.Output()
	var apps struct{ Items []application }
	if err != nil || json.Unmarshal(out, &apps) != nil {
		return errors.New("no answer from Argo CD")
	}
	in := region
	if in == "" {
		in = "*"
	}
	dirs, err := filepath.Glob(filepath.Join(d.GitOpsDir, "clusters", "*", env, in, "*", d.repository, service))
	if err != nil {
		return err
	}
	if len(dirs) == 0 {
		return fmt.Errorf("%s doesn't run in %s", service, strings.TrimSuffix(env+"/"+region, "/"))
	}
	for _, dir := range dirs {
		cluster := path.Base(strings.TrimSuffix(filepath.ToSlash(dir), "/"+d.repository+"/"+service))
		need := []struct{ component, cluster, service, name string }{
			{"hub-tenant", "", "", "its setup on the hub"},
			{"tenant", cluster, "", "its setup on " + cluster},
			{"service", cluster, service, service + " on " + cluster},
		}
		if _, err := os.Stat(filepath.Join(dir, "claims")); err == nil {
			need = append(need, struct{ component, cluster, service, name string }{"claims", cluster, service, "the claims of " + service + " on " + cluster})
		}
		for _, n := range need {
			if err := d.ready(ctx, commit, n.name, apps.Items, func(l map[string]string) bool {
				return l["stonekey.xyz/component"] == n.component && (n.cluster == "" || l["stonekey.xyz/cluster"] == n.cluster) && l["stonekey.xyz/service"] == n.service
			}); err != nil {
				return err
			}
		}
	}
	return nil
}

// ready says what is wrong with every application that is meant. There has to be one.
func (d *Delivery) ready(ctx context.Context, commit, name string, apps []application, meant func(labels map[string]string) bool) error {
	found := false
	for _, a := range apps {
		if !meant(a.Metadata.Labels) {
			continue
		}
		found = true
		if a.Status.Sync.Status != "Synced" || a.Status.Health.Status != "Healthy" {
			return fmt.Errorf("%s: %s, %s", name, orUnknown(a.Status.Sync.Status), orUnknown(a.Status.Health.Status))
		}
		if _, err := d.git(ctx, "merge-base", "--is-ancestor", commit, a.Status.Sync.Revision); err != nil {
			return fmt.Errorf("%s: still on an older commit", name)
		}
	}
	if !found {
		return fmt.Errorf("%s: not in Argo CD", name)
	}
	return nil
}

func orUnknown(s string) string {
	if s == "" {
		return "Unknown"
	}
	return s
}
