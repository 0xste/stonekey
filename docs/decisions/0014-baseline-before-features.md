# 14. One real cloud, recovery and upgrades before features

Status: accepted.

## Context
Much is built, and none of it has run on a real cloud.

## Decision
No new features until clusters are created from git, one cloud works with its claims, recovery is practised and timed, and upgrades are
measured. In that order.

## Not chosen
- **Canaries, KEDA, jobs and Postgres first:** more to repair when the base moves.

## Consequences
- Tenants wait for features.
- Google Cloud and GitHub's runners are on hold, so each step is done locally as far as it goes. Local clusters can't prove cloud identity,
  load balancers or signing by GitHub.

Details: [Roadmap](../platform/roadmap.md)
