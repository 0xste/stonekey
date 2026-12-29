# 7. Kyverno decides what may run, and refuses when it is down

Status: accepted.

## Context
Only trusted images may run in tenants' namespaces. Whatever checks that can itself break.

## Decision
Kyverno checks every new pod. If it is down, new pods are refused in tenants' namespaces and allowed in the platform's, so a cluster can
repair itself.

## Not chosen
- **Letting everything in while it is down:** a crash would open the door.
- **Refusing everywhere:** then Kyverno's own pods couldn't start either.
- **Kubernetes' built-in policies:** they can't check signatures.

## Consequences
- Running pods are never affected.
- Tenants' pods that move or scale while it is down wait for it. So on a new cluster it comes before tenants.
- It must never be scaled to zero: it then removes its own rules and lets everything in.

Details: [Kyverno](../platform/kyverno.md)
