# AGENTS.md

Rules and context for coding agents working in this repository.

## What this repo is

Stonekey is a platform pattern for declarative services, in one monorepo split by audience:

- **`tenant/`** is the contract service teams build against. A change here is a tenant-facing API change: keep it backwards compatible or call out the break.
- **`platform/`** is what the platform team operates. Changes here must never require a service repo change.
- **`local/`** is the laptop rig (KIND, emulators, edge) both sides use. Nothing in it ships to a real target.

| Path | What it is |
|---|---|
| `charts/workload/` | The hardened workload Helm chart. Tenants can only use the charts in [`charts/`](charts/README.md), and it is the only one so far. |
| `claims/` | What tenants can claim, one folder each with its form, claim API (a Crossplane v2 namespaced XRD), compositions and examples: Bucket, and Secret without the form and examples yet ([spec](docs/platform/claims.md)). Start one with `make claim NAME=<name>`, and run `make check-claim NAME=<name>` after every change. |
| `platform/claims/` | The checks for those. Never change them to make a kind of claim pass. |
| `tenant/example-service/` | A tenant repo, used by the tests. |
| `platform/inventory/` | `clusters.yaml` (clusters, and any reserved for some tenants; `role: mgmt` marks the hub), `regions.yaml` (regions, domains, geo routing). |
| `platform/targets/` | Chart overlays per target: `eks`, `gke`, `rke2`, and `local` for the KIND harness (provider `kind`). Tests in `platform/targets/tests/`. |
| `cli/` | The `stonekey` command, in Go, with its own versions (`cli/README.md`). `stonekey render` turns a tenant repo into rendered manifests + claims in the GitOps repo. |
| `platform/render/` | `stonekey.sh` (runs the CLI version in `cli-version`; `stonekey-render.sh` and `validate.sh` call it), `deliver.sh` (checked output to the deploy repository, in CI), `publish-platform.sh`, and the renderer bats tests in `tests/`. |
| `platform/bootstrap/` | Root Applications and ApplicationSets applied to the hub. |
| `platform/policy-tests/` | Good and bad objects for the Kyverno policies (`make test-policies`). |
| `docs/decisions/` | Decision records: why the platform works the way it does. |
| `platform/hub/` | What the hub (management cluster) runs: Crossplane packages, provider configs, compositions and their tests (`crossplane/tests/`), add-on ApplicationSets. |
| `platform/workload/` | What every workload cluster runs (gateway, Kyverno policies, the traffic map's sign-in), on the tainted platform node pool. |
| `local/kind/` | KIND configs: `mgmt.yaml` (hub), `workload.yaml` (control plane + platform node + tenant node). |
| `local/values/`, `local/manifests/` | Argo CD and Crossplane values, and the git-server manifest, for the local hub. |
| `local/emulators/` | Dex and OpenBao on the local hub. |
| `local/storage/` | Settings of AWS Emulator and Garage, the local stand-ins for S3 and an S3-compatible store, which run next to the clusters. |
| `local/images/`, `local/edge/`, `local/scripts/` | Local images, the geo edge, and scripts (register-cluster, registry, gitops-init, e2e, geo-e2e, image builds). |
| `docs/` | `docs/tenant/` (guide for service teams) and `docs/platform/` (architecture, spec, geo, local, in-cluster, DR). |

`build/gitops/` (the local GitOps repo, its own git repo) and `build/` are generated and gitignored.

## Hard rules

- **Spec first, then code.** A new feature starts as a draft spec PR with its open questions. Don't build it until the owner has answered them and approved the spec. See the [roadmap](docs/platform/roadmap.md).
- **Keep to the [architecture rules](docs/architecture.md).** It also says what to touch to add a cloud, claim, storage or add-on.
- **Keep the [checklist](docs/platform/status.md) true.** A PR that adds or changes a capability updates its row. ✅ only for what was tested there.
- **Always pass an explicit context:** `kubectl --context kind-<cluster>` and `helm --kube-context kind-<cluster>`. Never run `kubectl config use-context`, and never touch a context that isn't one of this repo's `kind-*` clusters: developer kubeconfigs often hold production clusters.
- **The GitOps repo is bot-only.** Change it by rendering (`platform/render/stonekey-render.sh`, `make publish-platform`), never by hand-committing. Its pre-commit hook rejects other authors.
- **Site-specific setup goes in `.local/local.mk`** (gitignored, included by the Makefile if present), never in tracked files. Corporate proxies, extra CA bundles and machine sizing belong there.
- **Pin versions exactly** (charts, packages, images). Dependabot bumps what it can read; `.github/dependabot.yml` lists the rest.
- Never edit `charts/workload/README.md` by hand; it's generated (below).

## Make targets

```sh
make help                 # every target
make test-all             # everything that needs no cluster (docs/testing.md)
make up-prod              # hub + the prod pair (local-prod-us1, local-prod-eu1)
make test CLUSTER=<c>     # end to end on one workload cluster, via the hub
make edge-up && make test-geo   # geo routing and failover through the local edge
make kubeconfig           # build/kubeconfig with only the local clusters
make down-all             # delete every local cluster
```

## Chart

- `values.yaml` is the reference; every parameter has a helm-docs `@section` annotation, and sections are separated by `# ---` comment blocks.
- Templates start with `{{- include "workload.validate" . }}`; validation lives in `_helpers.tpl`.
- Image: `<global.imageRegistry>/<image.repositoryBase>/<image.name>:<image.tag>`. Target overlays (`platform/targets/`) set the registry; `registry.example.com` is a placeholder.
- Tests: `charts/workload/tests/base/<area>/` per template, `platform/targets/tests/` per overlay. Run `make test-chart`.
- Regenerate the chart README: `mise run docs` (writes `charts/workload/README.md` from `README.md.gotmpl`).

## Style

- Shell: `set -euo pipefail`, bash 3.2 compatible (macOS), no reliance on zsh word splitting.
- Commits follow Conventional Commits (checked by `.pre-commit-config.yaml`).
