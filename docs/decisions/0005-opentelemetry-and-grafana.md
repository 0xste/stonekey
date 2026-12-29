# 5. OpenTelemetry collects, Grafana stores and shows

Status: accepted.

## Context
We need logs, metrics and traces per tenant, and must be able to move them elsewhere later.

## Decision
One OpenTelemetry collector per node sends everything to Loki, Mimir and Tempo on the hub, stored per tenant. Grafana shows it and checks
the alerts. kube-state-metrics and node-exporter provide the cluster's and the machines' numbers, under their usual names.

## Not chosen
- **Prometheus on each cluster:** another store to size, and no tenants.
- **Alertmanager:** Grafana already does alerts, on logs too.
- **Only the collector's own Kubernetes readings:** fewer parts, but its names fit none of the usual dashboards.

## Consequences
- When a hub is down so is its Grafana. Logs wait on the nodes for up to a day, metrics for a few minutes.
- A hosted service can take over by changing one address.

Details: [Metrics, logs and traces](../platform/observability.md)
