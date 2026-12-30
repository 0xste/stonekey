# Testing

Follows the [agent playbook](https://github.com/0xste/agent-playbook): a test pyramid, `helm-unittest`
for charts, kubeconform for manifests, throwaway `kind` clusters for end to end, pinned versions, and
one list of checks in pre-commit that CI runs.

**For now the checks run on the maintainer's Mac,** not on GitHub, whose runners are on hold. The same commands, all of them, on exactly the
code that gets merged. "Runs" below is what CI does once it is back.

## Layers
Test at the lowest layer that can catch the failure.

| Layer | Command | Catches | Runs |
| --- | --- | --- | --- |
| Static | `pre-commit run --all-files` | formatting, secrets, shell mistakes, broken links, stale chart README | every PR and `main` |
| Unit: renderer | `make test-render` | placement, overlays, tenancy, pruning, and what `validate.sh` rejects | every PR and `main` |
| Architecture | `make test-render` | a change that breaks a [decision](architecture.md), such as a script that depends on one cloud | every PR and `main` |
| Unit: publish | `make test-render` | what `publish-platform.sh` copies, and the inputs it refuses | every PR and `main` |
| Unit: chart | `make test-chart` | chart logic per target, snapshots | every PR and `main` |
| Unit: claims | `make test-crossplane` | compositions, bucket naming, invalid claims | every PR and `main` |
| Capabilities | `make test-capabilities` | a [capability](platform/capabilities.md) that isn't complete, makes more than it declares, or works on some platforms only | every PR and `main` |
| Schema | `make test-manifests` | rendered objects the API server would reject | every PR and `main` |
| Unit: policies | `make test-policies` | a policy that misses a bad object or reports a good one | every PR and `main` |
| Config | `make test-edge` | invalid edge proxy config | every PR and `main` |
| Unit: hub services | `make test-openbao` | OpenBao, sign-in, workspaces, telemetry, audit, Tetragon's events: each in a container | every PR and `main` |
| End to end | `make up`, render, `make test` | hub sync, bucket delivery, node pools, self-heal, tenant isolation, what its pods can reach, encryption between nodes, the traffic map, refused images, secrets (enter, read, refuse), OpenBao's restart and restore, the hub's network rules, the audit trail, who may use a bucket, a bucket that stays when its service leaves the cluster, a fix after a bad deploy, one tenant's broken setup, removing a tenant | every PR and `main` |
| Geo | `make up-prod`, `make test-geo` | regional routing, failover and recovery | Mondays, or on demand |

`make test-all` runs everything that needs no cluster.

## Which change needs what
| You changed | Add or update |
| --- | --- |
| Chart or target overlay | helm-unittest case; snapshot if output changed |
| Renderer or `publish-platform.sh` | bats case in `platform/render/tests/` |
| Composition or claim API | a claim in `platform/hub/crossplane/tests/` |
| A capability, or its form | `make check-capability NAME=<name>` has to pass. A new rule needs a broken example in `platform/capabilities/tests/` |
| Kyverno policy | a good and a bad object in `platform/policy-tests/`, and the count in the Makefile |
| Scripts, bootstrap, versions | the end-to-end run is the test |

`expected/` files and chart snapshots are for reviewing a change. They don't protect a rule, as anyone can store the new output.

A change to only Markdown files runs just the static checks.

A bug fix starts with a test that fails.

## Not covered
- **Cloud behaviour:** how a pod gets its identity, DNS providers, workload identity, real GCS ([local.md](platform/local.md#what-local-cant-tell-you)).
- **Podman:** CI runs `kind` on Docker.
- **Upgrades:** clusters are built fresh, so upgrading a running platform is untested.
- **Custom resources** without a published schema are skipped by the schema check.
- **The emulator** is the newest build, not a pinned one.

## Differences from the playbook
- End-to-end checks are a shell script, not [Chainsaw](https://github.com/kyverno/chainsaw). Move them when they next grow.
- The two images in `local/images/` use tags, not digests.
