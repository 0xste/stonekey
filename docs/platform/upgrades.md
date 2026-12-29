# Spec: platform upgrades

Status: **questions answered,** not built yet. Alerts are [their own design](alerts.md), and built.

## Goal
Upgrade a platform part without finding out in production that it breaks, and know how long it takes and what tenants notice.

## Today
`platform/` is one folder for all clusters, so a new Envoy Gateway version reaches every cluster on a hub at the same time. Every test
starts from an empty cluster, so no upgrade is ever tested.

## Proposal
- **In steps:** a new version goes to everything outside production first, and to production later, each a commit of its own.
- **Production is a pull request.** After a day without problems the change is opened for production, and the owner merges it.
- **Tested and timed:** one command installs the version on `main`, upgrades one part to the new one while the example service is called
  without a pause, and prints how long it took and how many requests failed. One part at a time: Kubernetes, Cilium, Argo CD, Crossplane,
  OpenBao, Kyverno, the gateway.
- **The network last and most careful.** Everything depends on Cilium, and today it reaches every cluster at once.

## Decided
- **A day outside production,** then production.
- **The owner approves production,** by merging that pull request.
- **Problems are written to a log at first,** like every other [alert](alerts.md).
- **It comes after recovery drills,** and is done on the local clusters first ([order](roadmap.md)).

## Done when
A version bump reaches only the clusters outside production, a broken one stops there, and every part above has a measured time and number of
failed requests in [status](status.md).
