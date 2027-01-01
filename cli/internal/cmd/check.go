package cmd

import (
	"github.com/spf13/cobra"

	"stonekey.xyz/cli/internal/check"
)

func newCheck(root *string) *cobra.Command {
	return &cobra.Command{
		Use:   "check <repo>/.stonekey/<service>",
		Short: "Check a service without deploying it",
		Long: `Check a service without deploying it, as the platform does before anything reaches the GitOps repository.

It writes nothing. Teams can run it too, but the platform never trusts their result. It takes the same environment as render, and needs
helm, gitleaks and kubeconform, which downloads the Kubernetes schemas once, into build/.`,
		Args: cobra.ExactArgs(1),
		RunE: func(c *cobra.Command, args []string) error {
			o, err := options(c, *root, args[0])
			if err != nil {
				return err
			}
			return check.Run(c.Context(), o)
		},
	}
}
