package cmd

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"

	"github.com/spf13/cobra"

	"stonekey.xyz/cli/internal/render"
	"stonekey.xyz/cli/internal/tenants"
)

func newTenants(root *string) *cobra.Command {
	c := &cobra.Command{
		Use:   "tenants",
		Short: "Look after services in repositories of their own",
		Long: `Look after services in repositories of their own (docs/platform/github-delivery.md).

Separate steps, so each gets only the rights it needs (.github/workflows/tenants.yml). check and compare read the tenant's files. The others talk to
GitHub through gh, with GH_TOKEN.

changes, compare and issue keep an issue in a tenant's repository for each change of the platform (docs/platform/change-review.md).

Environment:
  APP                        the GitHub App's own name (find, changes and issue)
  PLATFORM_PRIVATE           true if this repository is private: then private ones are listed too (find and changes)
  AGAIN                      true to list every default branch, also if we answered: after a lock, or a change to the platform (find)
  REPOSITORY                 the tenant's (check and answer)
  REPOSITORY_ID, SOURCE_SHA, PROVIDERS, DEPLOY_DIR  as for deliver render (check)
  PLATFORM_TOKEN             reads this repository, where GH_TOKEN is only for the tenants' (changes)
  DEPLOY_DIR                 a checkout of the deploy repository (changes)
  CHANGE                     one of the list from changes (compare and issue)
  SHA, MAIN, RUN_URL         the commit, whether it is the default branch's, and where this runs (answer)`,
	}
	c.AddCommand(&cobra.Command{
		Use:   "find",
		Short: "List commits without an answer from us, as JSON: the newest of every branch, wherever the GitHub App is installed",
		Args:  cobra.NoArgs,
		RunE: func(c *cobra.Command, _ []string) error {
			f, _, err := newFinder(*root, c.ErrOrStderr())
			if err != nil {
				return err
			}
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
	}, &cobra.Command{
		Use:   "changes",
		Short: "List the platform's changes that may need an issue in a tenant's repository, or have one that isn't finished, as JSON",
		Args:  cobra.NoArgs,
		RunE: func(c *cobra.Command, _ []string) error {
			f, dir, err := newFinder(*root, c.ErrOrStderr())
			if err != nil {
				return err
			}
			token, err := needed("PLATFORM_TOKEN")
			if err != nil {
				return err
			}
			deploy := deployDir(dir)
			if _, err := os.Stat(filepath.Join(deploy, "clusters")); err != nil { // or it looks as if nothing runs
				return err
			}
			return tenants.Follower{Finder: f, Root: dir, DeployDir: deploy, Token: token}.Changes(c.Context(), c.OutOrStdout())
		},
	}, &cobra.Command{
		Use:   "compare <repo> <result>",
		Short: "Check and render a tenant's repository with the platform before and after a change, and write what differs to a file",
		Args:  cobra.ExactArgs(2),
		RunE: func(c *cobra.Command, args []string) error {
			change, err := readChange()
			if err != nil {
				return err
			}
			dir, err := findRoot(*root)
			if err != nil {
				return err
			}
			return tenants.Compare(c.Context(), dir, change, args[0], args[1])
		},
	}, &cobra.Command{
		Use:   "issue <result>",
		Short: "Open, update or close the issue for a change, or leave it alone if it is right",
		Args:  cobra.ExactArgs(1),
		RunE: func(c *cobra.Command, args []string) error {
			change, err := readChange()
			if err != nil {
				return err
			}
			f, _, err := newFinder(*root, c.ErrOrStderr())
			if err != nil {
				return err
			}
			return f.Follow(c.Context(), c.OutOrStdout(), change, args[0])
		},
	})
	return c
}

func readChange() (tenants.Change, error) {
	var change tenants.Change
	text, err := needed("CHANGE")
	if err != nil {
		return change, err
	}
	if err := json.Unmarshal([]byte(text), &change); err != nil {
		return change, fmt.Errorf("CHANGE: %w", err)
	}
	return change, nil
}

// newFinder also returns the checkout it is for.
func newFinder(root string, warn io.Writer) (tenants.Finder, string, error) {
	dir, err := findRoot(root)
	if err != nil {
		return tenants.Finder{}, "", err
	}
	ours, err := render.PlatformRepository(dir)
	if err != nil {
		return tenants.Finder{}, "", err
	}
	app, err := needed("APP")
	return tenants.Finder{App: app, Ours: ours, Private: os.Getenv("PLATFORM_PRIVATE") == "true", Again: os.Getenv("AGAIN") == "true", Warn: warn}, dir, err
}

func needed(name string) (string, error) {
	if v := os.Getenv(name); v != "" {
		return v, nil
	}
	return "", fmt.Errorf("set %s", name)
}
