package cmd

import (
	"github.com/spf13/cobra"

	"stonekey.xyz/cli/internal/review"
)

func newReview(root *string) *cobra.Command {
	return &cobra.Command{
		Use:   "review <service> [<base>]",
		Short: "Say what a change does to a service on every cluster, and how risky it is",
		Long: `Say what a change does to a service on every cluster, and how risky it is (docs/platform/change-review.md). It deploys nothing.

It renders the service twice: as it is at <base>, a git ref of this checkout (default: origin/main), and as it is here. So it shows a
change of the service and one of the chart alike. The answer is Markdown.

Exit code 1: the change is refused. A high risk isn't an error.`,
		Args: cobra.RangeArgs(1, 2),
		RunE: func(c *cobra.Command, args []string) error {
			o, err := options(c, *root, args[0])
			if err != nil {
				return err
			}
			base := "origin/main"
			if len(args) == 2 {
				base = args[1]
			}
			return review.Run(c.Context(), o, base)
		},
	}
}
