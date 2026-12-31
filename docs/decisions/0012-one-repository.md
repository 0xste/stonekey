# 12. Everything for the platform in one repository

Status: accepted.

## Context
The code, the build workflow and the rendered output all need a home.

## Decision
This repository. The rendered output is on a branch of its own, `deploy`, where only the bot writes.

## Not chosen
- **A second, private repository for the rendered output:** two places to change, review and protect.

## Consequences
- The rendered output shows every tenant's settings, and this repository is public. So far the only tenants are examples of our own. Before a real one it moves out, or that tenant agrees.
- Tenants in other organisations can use the build workflow, because it is public.

Details: [Tenant delivery](../platform/tenant-delivery.md)
