# 8. A tenant is a GitHub repository

Status: accepted.

## Context
Something has to say who owns a namespace, its addresses and its data.

## Decision
The repository does. `<org>/<repo>` becomes the namespace `<org>--<repo>`, and is part of every address, bucket name and secret path.
We record GitHub's own ID for the repository, so a rename is safe and nobody can take over an old name.

## Not chosen
- **A list of who owns what:** one more thing to keep true.
- **Letting tenants choose a namespace:** two could choose the same.

## Consequences
- The scheme is in folders, namespaces, addresses and data. Changing it later means moving live data.
- Repository names with `--` are refused, and a renamed repository keeps its first name here.
- Moving a service to its own repository is a migration.

Details: [Tenant delivery](../platform/tenant-delivery.md)
