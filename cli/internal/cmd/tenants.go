package cmd

import (
	"fmt"
	"os"

	"github.com/spf13/cobra"

	"stonekey.xyz/cli/internal/render"
	"stonekey.xyz/cli/internal/tenants"
)

func newTenants(root *string) *cobra.Command {
	c := &cobra.Command{
		Use:   "tenants",
		Short: "Look after services in repositories of their own",
		Long: `Look after services in repositories of their own (docs/platform/github-delivery.md).

Separate steps, so each gets only the rights it needs (.github/workflows/tenants.yml). find and answer talk to GitHub through gh, with GH_TOKEN.

Environment:
  APP                        the GitHub App's own name (find)
  PLATFORM_PRIVATE           true if this repository is private: then private ones are listed too (find)
  AGAIN                      true to list every default branch, also if we answered: after a lock, or a change to the platform (find)
  REPOSITORY                 the tenant's (check and answer)
  REPOSITORY_ID, SOURCE_SHA, PROVIDERS, DEPLOY_DIR  as for deliver render (check)
  SHA, MAIN, RUN_URL         the commit, whether it is the default branch's, and where this runs (answer)`,
	}
	c.AddCommand(&cobra.Command{
		Use:   "find",
		Short: "List commits without an answer from us, as JSON: the newest of every branch, wherever the GitHub App is installed",
		Args:  cobra.NoArgs,
		RunE: func(c *cobra.Command, _ []string) error {
			dir, err := findRoot(*root)
			if err != nil {
				return err
			}
			ours, err := render.PlatformRepository(dir)
			if err != nil {
				return err
			}
			app, err := needed("APP")
			if err != nil {
				return err
			}
			f := tenants.Finder{App: app, Ours: ours, Private: os.Getenv("PLATFORM_PRIVATE") == "true", Again: os.Getenv("AGAIN") == "true"}
			return f.Find(c.Context(), c.OutOrStdout())
		},
	}, &cobra.Command{
		Use:   "check <repo> <answer> [patch]",
		Short: "Check every service in a repository, and write the answer to a file. With a patch, also save there what to deliver",
		Args:  cobra.RangeArgs(2, 3),
		RunE: func(c *cobra.Command, args []string) error {
			o, err := options(c, *root, "")
			if err != nil {
				return err
			}
			if o.Repository, err = needed("REPOSITORY"); err != nil {
				return err
			}
			o.GitOpsDir = deployDir(o.Root)
			return tenants.Check(c.Context(), o, args[0], args[1], append(args, "")[2]) // the workflow gives an empty one for no patch
		},
	}, &cobra.Command{
		Use:   "answer <answer>",
		Short: "Put an answer on its commit",
		Args:  cobra.ExactArgs(1),
		RunE: func(c *cobra.Command, args []string) error {
			var v [4]string
			for i, name := range []string{"REPOSITORY", "SHA", "MAIN", "RUN_URL"} {
				var err error
				if v[i], err = needed(name); err != nil {
					return err
				}
			}
			return tenants.Answer(c.Context(), c.OutOrStdout(), tenants.Commit{Repository: v[0], SHA: v[1], Main: v[2] == "true"}, args[0], v[3])
		},
	})
	return c
}

func needed(name string) (string, error) {
	if v := os.Getenv(name); v != "" {
		return v, nil
	}
	return "", fmt.Errorf("set %s", name)
}
