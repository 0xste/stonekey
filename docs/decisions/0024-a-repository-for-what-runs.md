# 24. What runs on the clusters has a repository of its own

Status: accepted. Replaces [12](0012-one-repository.md).

## Context
The bot commits every deploy, and this repository's `main` only takes pull requests with passing checks. Whoever can write the rendered output decides
what runs on the clusters.

## Decision
A second repository, `<this one>-deploy`. Only the bot can push to it, with a key that can do nothing else.

## Not chosen
- **A folder on `main`:** GitHub can only let a key past the rules of the whole branch, so the bot's key could also change the code, and whose images we trust.
- **A pull request for each deploy:** each one makes everybody's open pull requests out of date, and mixes deploys with code.
- **A branch of its own here:** tried first. Two histories with nothing in common in one repository, which confused people.

## Consequences
- It can become private by itself, before the first real tenant.
- One more repository to protect. `make deploy-repo` does it, and does it again if a setting changed.

Details: [Delivery on GitHub](../platform/github-delivery.md)
