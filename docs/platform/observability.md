# Spec: metrics, logs and traces

Status: questions answered. The stores and the collector run on the local hub and its workload cluster.

## Goal
Follow one request from the edge to a service, and see which tenant, service and cluster is unhealthy.

## Today
The chart tells every app to send OpenTelemetry data to the collector on its own node (`http://$(HOST_IP):4317`). What runs is
under [Built so far](#built-so-far).

## Proposal
- **Collector:** an OpenTelemetry Collector on every node of every workload cluster, as an add-on. It
  receives app data and collects container logs and node and pod metrics. It adds cluster, region, tenant
  and service itself, so an app can't claim to be another tenant.
- **Storage and screens:** Grafana with Loki (logs), Tempo (traces) and Mimir (metrics), on the hub.
  Real targets keep the data in object storage; locally it is lost with the hub.
- **Tenants kept apart from day one:** data is stored per tenant namespace (`<org>--<repo>`), using the tenant
  ID that [Loki](https://grafana.com/docs/loki/latest/operations/multi-tenancy/), Tempo and Mimir support.
  Data already stored together is hard to split later.
- **Platform signals:** Argo CD, Crossplane and Envoy Gateway metrics, visible to the platform team only.
- Only registered clusters can send data to the hub. If the hub is down, apps keep serving; the collector
  drops data rather than block them.

Not included: [alerts](alerts.md) and the [audit trail](audit.md) (their own pages), and eBPF instrumentation (not planned).

## Decided
- **It runs on the hub by default,** and the address the collectors send to is configurable, so another
  installation or Grafana Cloud can take over. Accepted: when the hub is down, so is Grafana.
- **Kept for 1 day:** logs, traces and metrics. The three values are side by side in
  [`platform/inventory/telemetry.yaml`](../../platform/inventory/telemetry.yaml), and nowhere else. Change one, then run
  `make publish-platform`. The data is really gone 2 to 5 hours after that, because each store deletes whole blocks and then waits.
- **On by default everywhere,** laptops included. It can be turned off, for CI jobs that don't need it.
- **Access:** the platform team first, then tenants, who see only their own data. Everyone signs in with GitHub,
  through the shared sign-in, which also decides who belongs to a tenant.

## Built so far
On the hub, in namespace `telemetry` (`platform/telemetry/`), as one Argo CD application:

| Part | For | Memory asked for | Most it may use |
| --- | --- | --- | --- |
| Loki | Logs | 128 MiB | 512 MiB |
| Tempo | Traces | 128 MiB | 512 MiB |
| Mimir | Metrics | 256 MiB | 768 MiB |
| Grafana | Screens | 160 MiB | 512 MiB |
| Hub metrics | Reads the state of every application from Argo CD, and Crossplane's and the stores' own numbers | 64 MiB | 128 MiB |

On every node of a workload cluster, the OpenTelemetry collector (`platform/hub/addons/telemetry-collector.yaml`), which
asks for 96 MiB and may use 256:
- **What it takes:** what apps send to port 4317 on their own node, containers' logs, and node and pod metrics. Also how services'
  requests end, from Envoy, and what the two tools below say.
- **Whose it is:** it removes what an app says about its cluster, namespace or pod, then looks up the pod by the address the
  data came from. Data that isn't from a pod on that node is dropped.
- **Tenant:** the pod's namespace, or `platform` for the platform's own. The service is the Deployment's name.
- **Where it sends:** one OpenTelemetry address, by default the hub's. Another one has to accept `X-Scope-OrgID`.
- **What Kubernetes knows,** such as a pod that can't start and why, comes from
  [kube-state-metrics](https://github.com/kubernetes/kube-state-metrics), one per cluster. It can't list secrets or configmaps. Each
  number goes to the tenant whose object it is about.
- **The machines** come from [node-exporter](https://github.com/prometheus/node_exporter), one per node, for the platform team. Both are
  in `platform/hub/addons/cluster-metrics.yaml`, and keep their usual names, which most ready-made dashboards expect.
- **When the hub is down,** logs wait on the node's disk, up to 256 MiB a node and for a day, and outlast a restart of the
  collector. Metrics and traces wait a few minutes in memory and are then dropped. Apps are not held up.

- **Each store is one process,** in plain manifests. Mimir's only chart runs every part as its own pods, and the charts for
  the others bring options and pods we'd have to turn off.
- **Every request names its tenant.** The platform's own data is under `platform`. Only the platform team's workspace
  in Grafana can search all of them.
- **Grafana:** `make telemetry-ui`, then <http://localhost:3000>. One [workspace per tenant](sign-in.md#decided), for
  everyone in its `CODEOWNERS`. What people save there goes when the pod restarts; dashboards to keep belong in git.
- **Dashboards** are short files in [`platform/telemetry/dashboards/`](../../platform/telemetry/dashboards), a title and a
  question per panel. Those in `everyone/` go to every workspace, over that tenant's own data; those in `platform/` only to the
  platform team: Kubernetes, Argo CD, Kyverno, Crossplane, Cilium, and telemetry itself. Each says why it is ours. All are
  tagged `managed-in-git`, the vendors' too, because changes made on screen don't stay. Tetragon's comes with [Tetragon](runtime-security.md).
- **The vendors' own dashboards** for Argo CD, Kyverno and Cilium are next to them, marked "(official)", for the platform team.
  The files are as published. [`vendor/lock.yaml`](../../platform/telemetry/dashboards/vendor/lock.yaml) says which repository,
  version, commit and licence each is from, with its checksum. A test fails when one was edited, or when we run another version
  than it is for. `local/scripts/update-dashboard.sh <name> <tag>` then fetches the right one.
- **`make check-dashboards`** asks the running hub every question in all of them, and fails for a panel without data. The
  vendors' panels that stay empty here are in the lock file, each with the reason.
- **The platform logs only what is wrong.** What tenants depend on (sign-in, secrets, the network, incoming requests, Argo CD)
  logs warnings and errors, the rest errors only. Of the incoming requests, only those that failed on our side (5xx) are logged. A
  [test](../../platform/render/tests/log-levels.bats) fails for a part that logs more, or a new one without a level.
  Who signed in and who touched a secret is always logged, for the [audit trail](audit.md). Crossplane can't be set lower than it is. Tenants choose for their own apps.
- **Data is on the pod's own disk,** at most 2 GiB each, and a new pod starts empty. Real hubs need object storage first.
- **To leave it out:** `TELEMETRY=off make publish-platform`. The next publish without it puts it back.
  For one cluster: `without: [telemetry]` in the inventory, then register it again. Its audit log isn't collected either, so not for
  production.

**Not built yet:** letting only registered clusters send. Today anything that reaches the hub's port 30318 can, under any tenant's name.

## Limits
On a laptop with one tenant this adds about 0.7 GB: 0.4 GB on the hub (Grafana 160 MB, Loki 100, Mimir 90, Tempo 40,
gateway 6) and about 90 MB for the collector on each workload node, which may use 256 MB at most.

## Done when
- A test sends one request through the edge and finds its trace, its log line and its metric in Grafana, all
  with the right tenant and cluster.
- After signing in with GitHub, one tenant's access can't read another tenant's data, and an app that names another tenant doesn't get
  its data stored there.

## Agents
Not built. Looked up on 30 December 2026, none of it tried. All of these are Apache 2.0, apart from Grafana's Assistant.

| | What it gives | For us |
| --- | --- | --- |
| [Grafana's MCP server](https://github.com/grafana/mcp-grafana) | An agent asks Grafana for metrics, logs, traces, alerts and dashboards. It has a switch for read-only | **First.** One server for all stores, with Grafana's rights |
| [HolmesGPT](https://github.com/HolmesGPT/holmesgpt) | Looks into an alert and says what the cause may be. Read-only, knows Loki, Tempo and Argo CD, and works with most models | **Second,** as an experiment: it is a CNCF sandbox project |
| [Argo CD's MCP server](https://github.com/argoproj-labs/mcp-for-argocd) | An agent asks what was deployed and why it isn't healthy | Later, if HolmesGPT isn't enough |
| [Tempo's own MCP server](https://grafana.com/docs/tempo/latest/api_docs/mcp-server/) | Traces only | No: Grafana's covers it |
| [kagent](https://github.com/kagent-dev/kagent) | Runs agents on Kubernetes | No: we don't need to run our own agents yet |
| [Grafana Assistant](https://grafana.com/docs/grafana/latest/ai-tools/grafana-assistant/self-managed/) | A chat inside Grafana | No: the part that thinks runs in Grafana Cloud, and our telemetry would pass through it |

To settle in its spec:
- **What leaves the platform.** Whatever an agent reads goes to the company behind its model, tenants' logs included.
- **Whose rights it has.** Those of the person who asks. A tenant's agent sees that tenant only.
- **It believes what it reads.** Anyone who can write a log line can write instructions to the agent. So it reads, and never changes anything.
