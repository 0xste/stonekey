# 18. You copy this and set it up yourself

Status: accepted.

## Context
It wasn't written down who Stonekey is for: a service that anyone can join, a product to install, or an example.

## Decision
An example that works. You copy this repository, put your own clusters and names in it, and run all of it yourself. Inside your company, any
team can bring its repository, from any of your GitHub organisations.

## Not chosen
- **One shared service for everyone:** a hub reaches every cluster and every secret, and tenants share clusters. That is fine between colleagues,
  not between strangers.
- **Versioned releases, with your own settings in a second repository:** easier to keep up to date, but more to build and explain than an example
  needs.

## Consequences
- Running it on a laptop has to stay easy, as that is how most people will meet it.
- Taking over later changes means merging them into your copy.
- This repository's name decides whose images are trusted, so it is set in one place, and a test keeps it that way.

Details: [README](../../README.md)
