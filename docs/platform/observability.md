# Spec: metrics, logs and traces

Status: questions answered. The hub side is built, but nothing sends data to it yet, and it has not run on a cluster.

## Goal
Follow one request from the edge to a service, and see which tenant, service and cluster is unhealthy.

## Today
The chart already tells every app to send OpenTelemetry data to a collector on its own node
(`http://$(HOST_IP):4317`). There is no collector, so the `local` target turns this off.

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

Not included: alerts and audit records (their own specs), and eBPF instrumentation (not planned).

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

- **Each store is one process,** in plain manifests. Mimir's only chart runs every part as its own pods, and the charts for
  the others bring options and pods we'd have to turn off.
- **Every request names its tenant.** The platform's own data is under `platform`. Grafana shows only that, until sign-in.
- **Grafana has no sign-in yet,** so there is no address for it: `kubectl --context kind-local-mgmt-1 -n telemetry
  port-forward svc/grafana 3000:3000`.
- **Data is on the pod's own disk,** at most 2 GiB each, and a new pod starts empty. Real hubs need object storage first.
- **To leave it out:** `TELEMETRY=off make publish-platform`. The next publish without it puts it back.

## Limits
The hub and one workload cluster already use about 5.5 GB on a laptop set to 8 GB, so this probably needs a
bigger setting. The first PR measures what it adds and updates the documented minimum. It gets its own CI job.

## Done when
- A test sends one request through the edge and finds its trace, its log line and its metric in Grafana, all
  with the right tenant and cluster.
- After signing in with GitHub, one tenant's access can't read another tenant's data, and an app that names another tenant doesn't get
  its data stored there.
