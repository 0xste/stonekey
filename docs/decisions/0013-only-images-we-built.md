# 13. Only images our own workflow built

Status: accepted.

## Context
An image can hold anything. A registry says where it is kept, not who made it.

## Decision
Tenants' images are built and signed by our workflow, from `main`, for their own repository. Clusters and delivery both check that. For
common software such as nginx we offer our own signed version.

## Not chosen
- **A list of allowed images or registries:** to maintain forever, and it proves nothing about the content.
- **A list of approved workflow versions:** the one on `main` is the approved one.

## Consequences
- One change to the workflow reaches every tenant, so it needs the most careful review.
- We have to keep our versions of common images patched.
- Clusters need a credential to check private images. That is still to be built.
- When a signature can't be checked, new pods wait ([why](0007-kyverno-refuses.md)).

Details: [Image trust](../platform/image-trust.md), [Kyverno](../platform/kyverno.md)
