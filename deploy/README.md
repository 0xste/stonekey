# deploy/

Rendered GitOps output for real targets. Argo CD on each environment's hub syncs from here.

- **Written only by a render bot** (a CI job you add; none ships in this repo), which runs
  `platform/render/stonekey-render.sh` with `GITOPS_MODE=monorepo GITOPS_DIR=deploy` and commits the result.
- **Human edits are break-glass only.** CODEOWNERS gates reviews on this path. A branch ruleset
  should also block direct pushes here from anyone but the render bot.
- **Layout** is the same as the local GitOps stand-in (`build/gitops/`, a separate gitignored repo):

```text
deploy/clusters/<provider>/<env>/<region>/<cluster>/<org>/<repo>/<service>/   workload + RENDER_INFO
deploy/clusters/<provider>/<env>/<region>/<cluster>/<org>/<repo>/<service>/claims/   hub claims
deploy/clusters/<provider>/<env>/<region>/<cluster>/_cluster/                  per-cluster config
deploy/clusters/<provider>/_hub/                                               hub tenancy
```

Point Argo CD at this repository with the `deploy/` path prefix, and set its webhook or
`argocd.argoproj.io/manifest-generate-paths` so that code commits elsewhere in the repo don't refresh
every Application. Local clusters never read this directory.
