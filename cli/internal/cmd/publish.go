package cmd

import (
	"os"
	"strings"

	"github.com/spf13/cobra"

	"stonekey.xyz/cli/internal/publish"
)

func newPublish(root *string) *cobra.Command {
	var environments string
	c := &cobra.Command{
		Use:   "publish",
		Short: "Put the platform's own layer in the GitOps repository",
		Long: `Put the platform's own layer in the GitOps repository, in platform/, and commit it as stonekey-bot.

Only Kubernetes manifests, as Argo CD applies all of it: the hub's from platform/hub/, platform/bootstrap/, claims/ and local/emulators/, and
those of every workload cluster from the other folders in platform/. Anything invalid fails before that repository is touched.

Environment:
  HUB               the hub to publish for (default: the local one in the inventory)
  GITOPS_DIR        the GitOps repository (default: build/gitops)
  NO_COMMIT         write the files but don't commit. Only this works for a hub that isn't local
  TELEMETRY         off: none of it, and the hub removes what is there
  TELEMETRY_AGENTS  on: the way in for agents
  TETRAGON          on: Tetragon, unless telemetry is off
  FROM_GITHUB       on: also run what is delivered on GitHub, next to what this machine renders
  SERVICES_OFF      services that the hub doesn't run, as <org>/<repo>/<service>, separated by spaces. Their claims stay
  START, STOP       a local cluster that the hub makes, or deletes
  GITHUB_CLIENT_ID, PLATFORM_ADMINS             real GitHub sign-in, and its admins: alice,bob
  ARGOCD_EXTRA_VALUES, CROSSPLANE_EXTRA_VALUES  more values files for these charts, separated by spaces
  INVENTORY, REGIONS  use these instead of the platform's own (tests)`,
		Args: cobra.NoArgs,
		RunE: func(c *cobra.Command, _ []string) error {
			general, err := options(c, *root, "")
			if err != nil {
				return err
			}
			o := publish.Options{
				Options:          general,
				Hub:              os.Getenv("HUB"),
				Off:              strings.Fields(os.Getenv("SERVICES_OFF")),
				Start:            os.Getenv("START"),
				Stop:             os.Getenv("STOP"),
				Telemetry:        os.Getenv("TELEMETRY") != "off",
				Agents:           os.Getenv("TELEMETRY_AGENTS") == "on",
				Tetragon:         os.Getenv("TETRAGON") == "on",
				GitHub:           os.Getenv("FROM_GITHUB") == "on",
				ClientID:         os.Getenv("GITHUB_CLIENT_ID"),
				Admins:           os.Getenv("PLATFORM_ADMINS"),
				ArgoCDValues:     strings.Fields(os.Getenv("ARGOCD_EXTRA_VALUES")),
				CrossplaneValues: strings.Fields(os.Getenv("CROSSPLANE_EXTRA_VALUES")),
			}
			if environments != "" {
				return publish.Environments(o, environments)
			}
			return publish.Run(c.Context(), o)
		},
	}
	c.Flags().StringVar(&environments, "environments", "", "only write what compositions know about each workload cluster, of any hub, into this `folder`")
	return c
}
