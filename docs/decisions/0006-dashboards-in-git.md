# 6. Dashboards and alerts live in git, the vendors' unedited

Status: accepted.

## Context
Dashboards made on screen are lost when Grafana restarts, and nobody knows where a copied one came from or what version it fits.

## Decision
Dashboards and alerts are files in this repository, tagged `managed-in-git`. Where a vendor publishes its own dashboard we use that file
unedited, with its repository, commit, version, licence and checksum in a lock file. Ours say why they aren't a vendor's.

## Not chosen
- **Copying and adjusting a vendor's:** nobody can tell our changes from theirs, or upgrade it.
- **Fetching them when Grafana starts:** it would then need the internet, and get whatever is there that day.
- **Grafana's own for Loki, Mimir and Tempo:** AGPL, and made for large installations.

## Consequences
- A test fails when a vendor's file was edited, or we upgrade a tool without its dashboard.
- Some of the vendors' panels stay empty here. The lock file says which, and why.

Details: [Metrics, logs and traces](../platform/observability.md)
