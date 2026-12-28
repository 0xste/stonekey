# Spec: metrics, logs and traces

Status: questions answered, not built yet.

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
- **Kept for:** logs 14 days, traces 7, metrics 90.
- **On by default everywhere,** laptops included. It can be turned off, for CI jobs that don't need it.
- **Access:** the platform team first, then tenants, who see only their own data. Everyone signs in with GitHub,
  through the shared sign-in, which also decides who belongs to a tenant.

## Limits
The hub and one workload cluster already use about 5.5 GB on a laptop set to 8 GB, so this probably needs a
bigger setting. The first PR measures what it adds and updates the documented minimum. It gets its own CI job.

## Done when
- A test sends one request through the edge and finds its trace, its log line and its metric in Grafana, all
  with the right tenant and cluster.
- After signing in with GitHub, one tenant's access can't read another tenant's data, and an app that names another tenant doesn't get
  its data stored there.
