# Approved charts
A service can use only the charts in this folder. It names one in its values, and gets the newest `0.2.x`:

```yaml
chart:
  name: workload
  version: "0.2"
```

| Chart | For |
| --- | --- |
| [`workload`](workload/README.md) | A web service |

The platform's rules hold for every chart: quotas, signed images, no root, and nothing outside the tenant's own namespace.

## A new version
- **A fix** raises the last number, `0.2.1` to `0.2.2`. Every service gets it with its next delivery.
- **A change a team can notice** raises the middle one, `0.2.2` to `0.3.0`. First tag the last `0.2.x`, on `main`: `git tag -s workload-v0.2.2 && git push origin workload-v0.2.2`. Services on `"0.2"` stay on that tag, and each team moves to
  `"0.3"` itself. With `0.4.0`, `"0.2"` is refused. What already runs keeps running.

Before `0.3.0` is merged, render a service on `"0.2"` too: the older chart gets the same settings from the platform as the new one, and refuses any it doesn't know.

## A new chart
A pull request that adds a folder here, with its own values schema and tests. For now it has to take the same settings from the platform as `workload` does (`global`, `fullnameOverride`, `serviceAccount`, `dns.target`).

A chart from elsewhere is copied in at a fixed version, never fetched while rendering. For a database or storage, use a [claim](../docs/tenant/README.md) instead: then the platform does the backups and upgrades.
