# Stonekey

Reference architecture for an internal Kubernetes platform. Run it locally, then adapt it.

## Run it
Needs the tools in [`.mise.toml`](.mise.toml) (`mise install`), and Podman or Docker with 8 CPUs and 14 GiB. Tried on ARM only.

```sh
export KIND_EXPERIMENTAL_PROVIDER=docker   # not for Podman
make up                                    # a hub and one cluster
PROVIDERS=kind make render                 # deploy the example service
make test                                  # test it end to end
make down-all                              # delete all of it
```

More: [local setup](docs/platform/local.md)

### Local pages
Each command keeps its page open until you stop it, and prints who to sign in as.

| Page | Shows | Open it with |
| --- | --- | --- |
| [Argo CD](http://localhost:8080) | What is deployed, and if it is healthy | `make ui` |
| [OpenBao](http://localhost:8200/ui/) | Teams' secrets | `make secrets-ui` |
| [Traffic map](http://localhost:12000) | Which service talks to which | `make traffic-map` |
| [Grafana](http://localhost:3000) | Logs, metrics and traces. Not there if published with `TELEMETRY=off` | `make telemetry-ui` |

Services answer on `http://<service>.<org>--<repo>.<region>.<env>.stonekey.localhost:8088`, after `make edge-up`.

## Principles
1. Simplicity over everything else.
2. Every service deploys the same way: one chart, one layout.
3. Secure defaults. Anything outside the standard is refused.
4. Tenants are isolated: namespace, network, permissions, quota.
5. High availability and disaster recovery from the start: two or more replicas, regional failover, rebuild from git.
6. Don't reinvent the wheel: open source, CNCF projects first.

[What works where](docs/platform/status.md)

## How it works

```mermaid
flowchart LR
  example["stonekey-example<br/>a team's services"] -->|push| stonekey["stonekey<br/>checks and renders"]
  stonekey -->|bot commits| deploy["stonekey-deploy<br/>what runs"]
  deploy -->|Argo CD pulls| clusters["clusters"]
```

- [`stonekey`](https://github.com/0xste/stonekey): the platform
- [`stonekey-example`](https://github.com/0xste/stonekey-example): an example tenant
- [`stonekey-deploy`](https://github.com/0xste/stonekey-deploy): rendered manifests, written by the bot

[Set up delivery from GitHub](docs/platform/github-delivery.md#turn-it-on)

## Adapt it

| What | Where |
| --- | --- |
| Name and owner | `platform/inventory/platform.yaml`, `.github/CODEOWNERS` |
| Clusters and regions | `platform/inventory/` |
| Cloud differences | `platform/targets/` |
| What teams can request | `claims/` |
| Deployment defaults | `charts/workload/` |
| Policies | `platform/workload/policies/` |

[What to touch for each change](docs/architecture.md#to-add)

## Docs
[Service teams](docs/tenant/README.md) · [Architecture](docs/architecture.md) · [Platform](docs/platform/README.md) · [Decisions](docs/decisions/README.md) · [Trade-offs](docs/why.md) · [Roadmap](docs/platform/roadmap.md)

[Apache-2.0](LICENSE) · [Security](SECURITY.md) · [Contributing](docs/CONTRIBUTING.md) · [Code of conduct](CODE_OF_CONDUCT.md)
