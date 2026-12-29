# Contributing

Thanks for contributing to Stonekey. Issues and pull requests are welcome.

## Setup

```sh
mise install                                                        # tools pinned in .mise.toml
helm plugin install --verify=false https://github.com/helm-unittest/helm-unittest  # chart tests; the plugin is not signed
pre-commit install && pre-commit install --hook-type commit-msg     # hooks in .pre-commit-config.yaml
```

The local platform needs a container runtime (Podman by default; see the [README](../README.md)). Anything specific
to your machine, such as an extra CA bundle behind a TLS-inspecting proxy, goes in a gitignored
`.local/local.mk`.

## Before opening a PR

- `make test-all` passes (renderer, chart, Crossplane, manifests, edge config). See [testing](testing.md).
- Changes under `tenant/` are tenant-facing API changes: say what changes for service teams in the PR.
- Changes to the platform or renderer: run the live tests too (`make up-prod`, `make test CLUSTER=local-prod-us1`, `make edge-up && make test-geo`) and say so in the PR.
- Chart changes: add or update tests under `tenant/chart/tests/` (overlay tests under `platform/targets/tests/`), bump `tenant/chart/Chart.yaml`, and regenerate the README with `mise run docs`.
- New pinned versions: exact versions only.

## Commits

[Conventional Commits](https://www.conventionalcommits.org), enforced by conventional-pre-commit
(`feat(chart): ...`, `fix(renderer): ...`, `docs: ...`).

## Layout

`tenant/` is the contract service teams build against, `platform/` is what the platform team runs, and `local/` is the local KIND rig. See [AGENTS.md](../AGENTS.md) for what lives where, the [tenant guide](tenant/README.md) and the [platform docs](platform/README.md).
