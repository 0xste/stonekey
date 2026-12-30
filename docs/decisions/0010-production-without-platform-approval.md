# 10. Tenants reach production without asking the platform

Status: accepted.

## Context
Tenants should be able to deploy with as little of the platform team as possible.

## Decision
Merging in the tenant's own repository is the approval. Checks, signatures and a healthy acceptance environment decide the rest, and
production follows one region at a time.

## Not chosen
- **A platform person merging each production change:** a queue, by people who don't know the service.
- **A fixed wait in acceptance:** Argo CD already says when it is healthy.

## Consequences
- A version that passes its health checks but gives wrong answers reaches every region within minutes, until there are canaries.
- The brakes are a [`LOCK` file](../platform/locks.md), or cancelling the run.
- The platform's own upgrades are different: a day outside production, then the owner merges a pull request.

Details: [Tenant delivery](../platform/tenant-delivery.md)
