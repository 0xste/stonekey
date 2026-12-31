# Spec: what the workload chart still needs

Status: **questions answered,** not built yet. It comes after the [working base](roadmap.md).

## Goal
Most services fit the one chart without a special case, and are safe by default.

## Today
The chart covers a web service: deployment, service, route, DNS, autoscaling and disruption budget, with strict
security defaults. Network rules between tenants have their [own design](network-isolation.md).

## Proposal, in this order
1. **Several workloads in one service:** for example a web part and a worker with the same image, settings and
   claims.
2. **Config files:** mount a file from the service's `deploy/` folder.
3. **Jobs:** in their [own spec](jobs.md).
4. **Scaling on requests:** in its [own spec](keda.md).

Left out until someone needs them: `statefulset`, extra containers next to the app, and raw Kubernetes objects. The
last one stays refused: it would get around every rule above.

## Decided
- **Workers without a web address are common,** so several workloads come before config files.
- **The platform releases new chart versions.** Fixes reach every service by themselves, and a version a team can notice is [the team's own step](../../charts/README.md#a-new-version).

## Done when
The example service uses each new feature on a local cluster.
