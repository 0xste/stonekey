# 3. One sign-in, with access from CODEOWNERS

Status: accepted.

## Context
Argo CD, Grafana and OpenBao each have their own users and roles. Three lists of who may see what would drift apart.

## Decision
Everyone signs in with GitHub, through one Dex per hub. What they may see comes from their repository's `CODEOWNERS`: owners of `*` get
all of it, owners of a service's folder that service.

## Not chosen
- **A list of our own:** another thing to keep up to date, and to forget someone on.
- **Each tool talking to GitHub itself:** three OAuth apps, and OpenBao can't.

## Consequences
- Removing someone from `CODEOWNERS` removes their access everywhere, at their next sign-in.
- When GitHub or Dex is down nobody new can sign in, so each tool keeps one emergency account.
- Dex moves to another Git host with one setting.

Details: [Sign-in](../platform/sign-in.md)
