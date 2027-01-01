package cmd

import (
	"cmp"
	"os"
	"path/filepath"
	"strings"

	"github.com/spf13/cobra"

	"stonekey.xyz/cli/internal/render"
)

func newRender(root *string) *cobra.Command {
	return &cobra.Command{
		Use:   "render <repo>/.stonekey/<service>",
		Short: "Render a service for every cluster it runs on, into the GitOps repository",
		Long: `Render a service for every cluster it runs on, into the GitOps repository.

Anything invalid fails the whole render before that repository is touched.
Exit code 3: a LOCK held part of it, and the rest is written (docs/platform/locks.md).

Environment:
  REPOSITORY     <org>/<repo> that was really fetched (default: the origin of the checkout it is in)
  REPOSITORY_ID  the host's ID of that repository. A renamed one keeps its folder, and no other can take its name
  SOURCE_SHA     the commit it is rendered from, for RENDER_INFO
  GITOPS_DIR     the GitOps repository (default: build/gitops)
  GITOPS_URL     where the hub reads it from (default: the hub's git in the inventory)
  GITOPS_MODE    monorepo: GITOPS_DIR is a folder in a larger repository, so never make or commit one
  NO_COMMIT      write the files but don't commit
  PROVIDERS      providers to render, separated by spaces (default: all in the inventory)
  CHART_DIR, INVENTORY, REGIONS, QUOTAS, TARGETS_DIR  use these instead of the platform's own (tests)`,
		Args: cobra.ExactArgs(1),
		RunE: func(c *cobra.Command, args []string) error {
			o, err := options(c, *root, args[0])
			if err != nil {
				return err
			}
			return render.Run(c.Context(), o)
		},
	}
}

// options are what the environment says, for a service.
func options(c *cobra.Command, root, service string) (render.Options, error) {
	dir, err := findRoot(root)
	if err != nil {
		return render.Options{}, err
	}
	env := func(name string, in ...string) string {
		return cmp.Or(os.Getenv(name), filepath.Join(append([]string{dir}, in...)...))
	}
	return render.Options{
		Version:      Version,
		Root:         dir,
		ServiceDir:   service,
		Repository:   os.Getenv("REPOSITORY"),
		RepositoryID: os.Getenv("REPOSITORY_ID"),
		SourceSHA:    os.Getenv("SOURCE_SHA"),
		GitOpsDir:    env("GITOPS_DIR", "build", "gitops"),
		GitOpsURL:    os.Getenv("GITOPS_URL"),
		Monorepo:     os.Getenv("GITOPS_MODE") == "monorepo",
		NoCommit:     os.Getenv("NO_COMMIT") != "",
		Providers:    strings.Fields(os.Getenv("PROVIDERS")),
		ChartDir:     os.Getenv("CHART_DIR"),
		Inventory:    env("INVENTORY", "platform", "inventory", "clusters.yaml"),
		Regions:      env("REGIONS", "platform", "inventory", "regions.yaml"),
		Quotas:       env("QUOTAS", "platform", "inventory", "quotas.yaml"),
		TargetsDir:   env("TARGETS_DIR", "platform", "targets"),
		Stdout:       c.OutOrStdout(),
		Stderr:       c.ErrOrStderr(),
	}, nil
}
