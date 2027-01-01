# Roadmap

What comes next, in order. What works today is in [status.md](status.md). A phase starts when the one before it is done.

## How each item gets built
1. **Spec:** a draft PR with the goal, a proposal and the open questions, each with a suggested answer.
2. **Questions:** the owner answers them, and the spec is updated until nothing is left to guess.
3. **Approval:** the owner approves and the spec is merged.
4. **Code:** only then, in small PRs that link to the spec, tests first.

## What it is for
**The platform runs itself, so people's time goes into new features.** Upgrades, repairs and scaling happen without anybody, and a person is called only when something stopped.
New kinds of claim all come through [one form, with the same security questions](claims.md), which is what makes them quick to add.

## Phases
**A working base comes before features** ([why](../decisions/0014-baseline-before-features.md)). Building on Google Cloud and GitHub's
runners are on hold, so each phase is done locally as far as it goes.

| Phase | Item | Spec | Waits for |
| --- | --- | --- | --- |
| **1. Clusters from git** | No local address or provider in the bootstrap files, and add-ons chosen per cluster | [agreed](gitops-bridge.md) | |
| | The platform's files for a real hub, with nothing local in them | [agreed](real-hub.md) | |
| | Cluster API on the hub, tried on the laptop | [agreed](clusters.md) | |
| **2. First real clusters** | A workload cluster at Hetzner, with the hub on a second one | [agreed](hetzner.md) | Parked, until somebody needs it |
| | TLS to OpenBao, and proof of which cluster sends telemetry | to write, one each | |
| | A credential, so Kyverno can check private images | small | |
| | How long each kind of log is kept. The audit trail gets a way out of its own: the collector also writes it straight to S3 or another store, write-once | to write | |
| | Our own copies of other people's images | [agreed](image-trust.md) | |
| | People sign in to clusters under their own name, so the audit trail can say who | to write | |
| | All data: the access goes with the claim, and a job cleans up later, on one schedule | [agreed](unclaimed.md) | |
| | Hardening after a security review: least privilege for our own tools, two layers everywhere, and the public way in | [agreed](hardening.md) | |
| | What Crossplane may do: many small identities in place of admin | [agreed](crossplane-rights.md) | |
| | How AWS is laid out: an account and a network per tenant and environment, one for the hub, one central router as the only way between networks, IPv6 next to IPv4. Control planes [private from the start](hardening.md#public-networking), and how the laptop reaches the first one | to write, just before AWS | |
| | How it runs on Google Cloud: inside an existing organisation, a project per tenant and environment for what tenants claim, private GKE clusters | [draft](gcp.md) | Four answers |
| | Everything on a real cluster: network, claims, sign-in, signing, delivery | none, it's the test | An AWS account, GitHub's runners |
| **A paved path** | Anyone can add a kind of claim with an AI agent, and checks nobody can bend keep tenants safe. The form and the quick checks now, next to everything else. The checks on a cluster once the hub makes clusters | [agreed](claims.md) | |
| | Something complex with an operator, such as ClickHouse, as a kind of claim on machines of its own | [draft](claim-operators.md) | Four answers |
| | Better telemetry without new programs: alerts for slow services and lack of memory, links between logs and traces, a target for every service, and noticing what got lost | [agreed](telemetry-shortlist.md) | |
| | Agents can read telemetry: Grafana's own [MCP server](https://github.com/grafana/mcp-grafana), read-only, on the hub behind our sign-in. Then something that looks into an alert by itself, [HolmesGPT](https://github.com/HolmesGPT/holmesgpt). [What we looked at](observability.md#agents) | [agreed](telemetry-agents.md) | |
| | Agents reach their models through one central service of ours, such as [LiteLLM](https://github.com/BerriAI/litellm), and only models under contract. Quite a bit later | to write | |
| | Network rules between the hub's own programs: everything closed that isn't listed | [agreed](hub-network.md) | |
| | One page for a tenant: health, deploys, alerts, claims, notices and later cost. It only looks, and has no way into the hub | [agreed](tenant-page.md) | |
| | Managing clusters goes first when a hub is busy, and something outside says when a hub is down ([how hubs grow](../decisions/0022-how-hubs-grow.md)) | to write | |
| **3. Recovery** | The drills, one command each and timed, and a copy of the GitOps repo on another Git host | [agreed](recovery-drills.md) | |
| **4. Upgrades** | The whole fleet by itself: the hub, then development to production, cluster by cluster and zone by zone, each one timed | [agreed](upgrades.md) | |
| | What an engineer sees before something changes: the real diff, its risk, and a sign-off only when the risk is high | [agreed](change-review.md) | |
| **5. Features** | A daily scan of every image that runs | [agreed](image-scanning.md) | |
| | Canaries: a new version gets a little traffic first, and goes back by itself if requests fail | to write | |
| | Scaling on requests, down to zero if a team asks, with KEDA | [agreed](keda.md) | |
| | Scheduled and one-off jobs, each in one region | [agreed](jobs.md) | |
| | Several workloads in one service, config files | [agreed](chart-next.md) | |
| | Handing a bucket to another service or tenant | [agreed](moving-buckets.md) | |
| | Sharing a claim between services, and read-only access | to write | |
| | A second person approves changes to production secrets | to write, from this [goal](secrets.md#how-a-tenant-enters-a-value) | |
| | Postgres as a claim, with Flyway for schema changes, as the test of the paved path | to write, from this [design](claims-next.md) | |

## Later
- **Enterprise: a [private network](private-network.md)** (VPN) for hubs, clusters and people. The design is agreed, but the example doesn't need it: on
  a laptop nothing is public. Whoever runs a real hub needs this or a VPN of their own.
- **Kafka, one technology for both uses:** topics as a claim for tenants, and a queue in front of the telemetry stores once
  many clusters send. Separate clusters, so a flood of logs can't slow a tenant down, and tenants' Kafka runs beside their
  services, not on the hub. We looked at NATS and chose one technology for both. Data in object storage: compare [AutoMQ](https://github.com/AutoMQ/automq) with Kafka's own
  [diskless topics](https://cwiki.apache.org/confluence/display/KAFKA/KIP-1150%3A+Diskless+Topics) by then.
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
- Each piece of work has its own Git worktree and its own folders, and starts only on an approved spec.
- The inventory, bootstrap files, `Makefile`, CI and `spec.md` are shared. Change them in a small PR of their own, and merge it before
  work that depends on it.
- Only one heavy test at a time on one machine, and one user of the local clusters.
- Several PRs may merge after one full run, if that run was on exactly the combined code.
