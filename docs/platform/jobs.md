# Spec: scheduled and one-off jobs

Status: **questions answered,** not built yet. It comes after the [working base](roadmap.md).

## Goal
Teams can run a scheduled job or a one-off job with the same chart and defaults as a service.

## Today
`workloadType` accepts `cronjob` and `job`, then fails with "not implemented yet".

## Decided
- Exactly one region, or the render fails. Two regions would run the job twice.
- `statefulset` stays not implemented for now.
- **If its region is down, a job waits.** The other region might not have the data.
- **A `job` runs on every deploy,** the usual way to run a migration.
- **A team can go past the 1-hour limit,** up to 24 hours.

## Proposal
- **`cronjob`:** `schedule` is required, in UTC. Runs never overlap. The last 3 successful and 3 failed runs
  are kept.
- **`job`:** Argo CD replaces it on every deploy, so it runs again each time.
- **Both:** 2 retries, stopped after 1 hour unless the team sets more, no Service, route or health checks. Same security settings,
  config and claims as a deployment.

## Done when
Chart tests cover both kinds, two regions are refused, and both have run on a local cluster.
