# Roadmap

What comes next, in order. What works today is in [status.md](status.md). A phase starts when the one before it is done.

## How each item gets built
1. **Spec:** a draft PR with the goal, a proposal and the open questions, each with a suggested answer.
2. **Questions:** the owner answers them, and the spec is updated until nothing is left to guess.
3. **Approval:** the owner approves and the spec is merged.
4. **Code:** only then, in small PRs that link to the spec, tests first.

## Phases

| Phase | Item | Spec | Needs |
| --- | --- | --- | --- |
| **0. Finish** | Tests: tenant isolation, removing a tenant | none, tests only | |
| | Move code the platform scripts share out of `local/` | none, no change in behaviour | |
| **1. First real tenant** | Automatic delivery from tenant repositories | spec | |
| | Trusted images: signing, and our own copies of others' | spec | #51, for refusing the rest |
| | Lock files in the GitOps repo | spec | |
| | Network isolation between tenants | spec | |
| | Cilium as the network, before the first tenant that calls the internet | [design](network-isolation.md) | Network isolation; tried on a real GKE cluster before one that matters |
| | One sign-in for Argo CD, Grafana and OpenBao | spec | |
| | Secrets, with OpenBao, entered by the tenants themselves | spec | One sign-in, for the page |
| | Bucket access and safety | [design](claims-next.md) | A Google Cloud project, for the last step |
| | Adopting buckets that already exist, and moving a service without losing its data | [proposal](data-deletion.md#proposed-adopt-and-keep) | Before a cluster is replaced |
| **2. Safe and visible** | Kyverno policies | spec | |
| | Metrics, logs and traces: OpenTelemetry and Grafana | spec | |
| | Telemetry: a queue on each node's disk for when the hub is away, and a limit per tenant | [design](observability.md) | Before the first real hub |
| | TLS to OpenBao, and proof of which cluster sends telemetry | to write, one spec each | Before the first real hub |
| | Alerts, written to a log at first | [design](alerts.md) | #50 |
| | Watching what runs, with Tetragon | [design](runtime-security.md) | |
| | Cilium's traffic map (Hubble) in the browser, for the platform team only, behind the [shared sign-in](sign-in.md) | small, no spec | Tetragon |
| | Canaries: a new version gets a little traffic first, and goes back by itself if requests fail | to write | Alerts, for the same measurements |
| | KEDA | spec | #50, to scale on metrics |
| **3. Day 2** | Finish the GitOps bridge, and create real clusters: GKE first, with Crossplane | spec | A Google Cloud project, for the last step |
| | Audit trail, ready for SOC 2 and ISO 27001 | [design](audit.md) | |
| | How long each kind of log is kept, and write-once storage for the audit trail | to write | Before the first real hub |
| | Recovery drills | spec | |
| | Platform upgrades, in steps | spec | |
| **4. More for tenants** | Several workloads in one service, config files | spec | |
| | Scheduled and one-off jobs | spec | |
| | Sharing a claim between services, and read-only access | to write | Bucket access |
| | A second person approves changes to production secrets | to write, from this [goal](secrets.md#how-a-tenant-enters-a-value) | Tenants enter their own secrets |
| | Postgres as a claim, with Flyway for schema changes, once a tenant needs it | to write, from this [design](claims-next.md) | Bucket access, secrets |

## Later
- **Kafka, one technology for both uses:** topics as a claim for tenants, and a queue in front of the telemetry stores once
  many clusters send. Separate clusters, so a flood of logs can't slow a tenant down, and tenants' Kafka runs beside their
  services, not on the hub. Data in object storage: compare [AutoMQ](https://github.com/AutoMQ/automq) with Kafka's own
  [diskless topics](https://cwiki.apache.org/confluence/display/KAFKA/KIP-1150%3A+Diskless+Topics) by then.
- **Tenant quotas**, before there are many tenants.
- **A copy of every image near each region,** so new pods still start when GitHub's registry is down. The cloud's own
  registry where there is one; on bare metal [zot](https://zotregistry.dev), or [Harbor](https://goharbor.io) if we need
  its access rules. Signatures have to be copied too.
- **Rollouts and manual approval with Argo's own features,** in place of our workflow's one region at a time. Today
  [Progressive Syncs](https://argo-cd.readthedocs.io/en/stable/operator-manual/applicationset/Progressive-Syncs/) turns
  off reverting manual changes, and one unhealthy service would hold up the others.
- **More machines when pods don't fit:** GKE's own autoscaling there, [Karpenter](https://karpenter.sh) on EKS.
- **A preview for each pull request,** once a tenant asks. It needs its own, weaker image rule that production never accepts.
- **Custom hostnames**, `statefulset`, and building RKE2 clusters on bare metal.
- **Making this repository public.**

## Not planned
- **eBPF instrumentation** (closed): no service needs it, and it can see every process on a node.

## Working in parallel
After phase 0, up to three agents, each in its own Git worktree and with its own folders:

| Agent | Works in |
| --- | --- |
| **Delivery** | `platform/render/`, `tenant/` |
| **Add-ons** | `platform/hub/`, `platform/workload/` |
| **Tests and recovery** | `local/`, test suites, recovery docs |

- An agent starts only on an approved spec, and has one PR open at a time (a stack counts as one).
- The inventory, bootstrap files, `Makefile`, CI and `spec.md` are shared. Change them in a small PR of their own
  and merge it before work that depends on it.
- PRs merge one at a time, each up to date with `main` and green.
- One agent at a time uses the local clusters. The others rely on CI.
