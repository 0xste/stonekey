// Package cmd holds the commands. They only read flags and the environment: the work is in the other packages.
package cmd

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"

	"github.com/spf13/cobra"

	"stonekey.xyz/cli/internal/render"
)

// Execute runs the command line and returns the exit code.
func Execute(ctx context.Context) int {
	err := newRoot().ExecuteContext(ctx)
	var held *render.HeldError
	switch {
	case err == nil:
		return 0
	case errors.As(err, &held):
		fmt.Fprintln(os.Stderr, held)
		return 3
	default:
		fmt.Fprintln(os.Stderr, "error:", err)
		return 1
	}
}

// Version is set when a release is built: go build -ldflags "-X stonekey.xyz/cli/internal/cmd.Version=v0.1.0".
var Version = "unreleased"

func newRoot() *cobra.Command {
	var root string
	c := &cobra.Command{
		Use:           "stonekey",
		Short:         "Run the Stonekey platform",
		Version:       Version,
		SilenceUsage:  true,
		SilenceErrors: true,
	}
	c.PersistentFlags().StringVar(&root, "root", "", "the Stonekey checkout (default: the one this is run in)")
	c.AddCommand(newCheck(&root), newDeliver(&root), newPublish(&root), newRender(&root), newReview(&root), newTenants(&root))
	return c
}

// findRoot returns dir, or else the checkout around the current folder.
func findRoot(dir string) (string, error) {
	if dir != "" {
		return filepath.Abs(dir)
	}
	dir, err := os.Getwd()
	if err != nil {
		return "", err
	}
	for {
		if _, err := os.Stat(filepath.Join(dir, "platform", "inventory", "platform.yaml")); err == nil {
			return dir, nil
		}
		up := filepath.Dir(dir)
		if up == dir {
			return "", errors.New("not in a Stonekey checkout; go to one, or use --root")
		}
		dir = up
	}
}
