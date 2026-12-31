# 12. Everything for the platform in one repository

Status: replaced by [24](0024-a-repository-for-what-runs.md).

## Context
The code, the build workflow and the rendered output all need a home.

## Decision
This repository, private for now.

## Not chosen
- **A second, private repository for the rendered output:** two places to change, review and protect.

## Consequences
- The rendered output shows every tenant's settings. It has to move, or every tenant has to agree, before this can be public.
- Tenants in other organisations can only use the build workflow once it is public. The two pull against each other.

Details: [Tenant delivery](../platform/tenant-delivery.md)
