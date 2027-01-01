package cmd

import (
	"cmp"
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"time"

	"github.com/spf13/cobra"

	"stonekey.xyz/cli/internal/deliver"
)

func newDeliver(root *string) *cobra.Command {
	c := &cobra.Command{
		Use:   "deliver",
		Short: "Deliver a service to the repository that says what runs on the clusters",
		Long: `Deliver a service to the repository that says what runs on the clusters (docs/platform/github-delivery.md).

Separate steps, so the one that reads the tenant's files has no key (.github/workflows/tenants.yml).

Environment:
  REPOSITORY, REPOSITORY_ID  the tenant's, as for render
  SOURCE_SHA                 the commit it is delivered from
  DEPLOY_DIR                 a checkout of the deploy repository (default: build/deploy, cloned without a key if it isn't there)
  RUN_URL                    where it ran, for the commit message
  PROVIDERS                  which to render for (default: every real one)
  HUB_CONTEXT                how kubectl reaches Argo CD, for rollout (default: the current one)
  HEALTHY_TIMEOUT, HEALTHY_EVERY  how long rollout waits and how often it asks, in seconds (default: 900 and 10)`,
	}
	type step func(d *deliver.Delivery, ctx context.Context, args []string) error
	add := func(use, short string, args int, run step) {
		c.AddCommand(&cobra.Command{Use: use, Short: short, Args: cobra.ExactArgs(args), RunE: func(c *cobra.Command, args []string) error {
			d, err := newDelivery(c, *root)
			if err != nil {
				return err
			}
			return run(d, c.Context(), args)
		}})
	}
	add("render <repo>/.stonekey/<service> <patch>", "Check a service, render it, and save the changes as patches: one for production's regions each, and one for the rest", 2,
		func(d *deliver.Delivery, ctx context.Context, args []string) error {
			return d.Render(ctx, args[0], args[1])
		})
	add("copy <patch>", "Refuse anything but the tenant's own files outside production, then push", 1,
		func(d *deliver.Delivery, ctx context.Context, args []string) error { return d.Copy(ctx, args[0]) })
	add("rollout <patch>", "Deliver to production: once acceptance is healthy, one region after another", 1,
		func(d *deliver.Delivery, ctx context.Context, args []string) error { return d.Rollout(ctx, args[0]) })
	return c
}

// deployDir is the checkout of the deploy repository.
func deployDir(root string) string {
	return cmp.Or(os.Getenv("DEPLOY_DIR"), filepath.Join(root, "build", "deploy"))
}

func newDelivery(c *cobra.Command, root string) (*deliver.Delivery, error) {
	o, err := options(c, root, "")
	if err != nil {
		return nil, err
	}
	o.GitOpsDir = deployDir(o.Root)
	d, err := deliver.New(c.Context(), o)
	if err != nil {
		return nil, err
	}
	d.RunURL, d.HubContext = os.Getenv("RUN_URL"), os.Getenv("HUB_CONTEXT")
	for _, v := range []struct {
		name     string
		fallback time.Duration
		into     *time.Duration
	}{{"HEALTHY_TIMEOUT", 15 * time.Minute, &d.HealthyTimeout}, {"HEALTHY_EVERY", 10 * time.Second, &d.HealthyEvery}} {
		*v.into = v.fallback
		if text := os.Getenv(v.name); text != "" {
			seconds, err := strconv.Atoi(text)
			if err != nil {
				return nil, fmt.Errorf("%s '%s' must be a number of seconds", v.name, text)
			}
			*v.into = time.Duration(seconds) * time.Second
		}
	}
	return d, nil
}
