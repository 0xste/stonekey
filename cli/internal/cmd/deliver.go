package cmd

import (
	"cmp"
	"os"
	"path/filepath"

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
  RUN_URL                    where it ran, for the commit message`,
	}
	c.AddCommand(&cobra.Command{
		Use:   "copy <patch>",
		Short: "Refuse anything but the tenant's own files outside production, then push",
		Args:  cobra.ExactArgs(1),
		RunE: func(c *cobra.Command, args []string) error {
			d, err := newDelivery(c, *root)
			if err != nil {
				return err
			}
			return d.Copy(c.Context(), args[0])
		},
	})
	return c
}

func newDelivery(c *cobra.Command, root string) (*deliver.Delivery, error) {
	o, err := options(c, root, "")
	if err != nil {
		return nil, err
	}
	o.GitOpsDir = cmp.Or(os.Getenv("DEPLOY_DIR"), filepath.Join(o.Root, "build", "deploy"))
	return deliver.New(c.Context(), o, os.Getenv("RUN_URL"))
}
