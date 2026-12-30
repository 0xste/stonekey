# deploy/

Rendered GitOps output for real targets. Meant for the two real hubs (production, and
everything else). No hub reads it yet.

- **Written only by the bot**, `stonekey-bot`, in the [`deliver` workflow](../.github/workflows/deliver.yml). When
  the values or claims of `tenant/example-service` change on `main`, it checks and renders the service, then commits
  the result here. The commit names the source commit and the run. Production isn't delivered yet
  ([design](../docs/platform/tenant-delivery.md)).
- **To deliver again**, for example after a chart change: run the workflow by hand. It always uses the newest `main`.
- **Human edits are break-glass only.** CODEOWNERS gates reviews on this path. A branch ruleset
  should also block direct pushes here from anyone but the bot.
- **Layout** is the same as the local GitOps stand-in (`build/gitops/`, a separate gitignored repo):

```text
deploy/clusters/<provider>/<env>/<region>/<cluster>/<org>/<repo>/<service>/   workload + RENDER_INFO
deploy/clusters/<provider>/<env>/<region>/<cluster>/<org>/<repo>/<service>/claims/   hub claims
deploy/clusters/<provider>/<env>/<region>/<cluster>/_cluster/                  per-cluster config
deploy/clusters/_hub/<hub>/                                                    hub tenancy
```

Point Argo CD at this repository with the `deploy/` path prefix, and set its webhook or
`argocd.argoproj.io/manifest-generate-paths` so that code commits elsewhere in the repo don't refresh
every Application. Local clusters never read this directory.
