# Spec: scaling on requests and events, with KEDA

Status: **questions answered,** not built yet. It comes after the [working base](roadmap.md).

## Goal
Scale a service on the requests it gets, down to zero if its team wants that. Later also on a queue, a metric or the time of day.

## Today
The chart can create a normal Kubernetes autoscaler, on CPU and memory.

## Proposal
- **KEDA on every workload cluster,** on the platform nodes, as an add-on.
- **Requests first,** with KEDA's [add-on for web traffic](https://github.com/kedacore/http-add-on). It counts requests on the cluster itself,
  so scaling carries on while the hub is down.
- **Only services that ask for it** go through the add-on. The others keep today's path, with nothing extra in between.
- **To zero, if the team says so.** The add-on holds the first request while a pod starts, so that one is slow. Without the setting, the
  smallest number is what the service has today.
- **Teams set it under the chart's `autoscaling` values:** a target for requests, a maximum, which is required, and optionally zero.
- **One kind or the other.** KEDA [creates its own autoscaler](https://keda.sh/docs/latest/concepts/scaling-deployments/), so the chart refuses
  both at once.

## Decided
- **Scale on requests first.**
- **Zero is allowed when a team asks for it,** also for a service with a web address.
- **Normal CPU scaling stays** for everyone else. It works without KEDA.

## To try before building the rest
- The web add-on is still beta, and small changes between versions are expected. Pin it, and read its notes at each upgrade.
- How it fits our gateway and the closed network: requests would reach a service from the add-on, not from the gateway.
- How long the first request really waits, with our signature check and secrets in the way. If it is too long, say so in the tenant guide.
- What happens to requests when the add-on itself is down. It needs more than one copy.

## Done when
A test service goes from zero to one on its first request, without an error, scales up under load and back to zero, and using both kinds is
refused.
