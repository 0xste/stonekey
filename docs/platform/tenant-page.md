# Spec: one page for a tenant

Status: **agreed.** Nothing here is built.

## Goal
A tenant opens one page and sees everything about its services: are they well, what is deployed where, what alerts, what costs what, and what the platform is about to do. The page can't
change anything, and breaking into it gives nobody a way into the platform.

## Today
Grafana, Argo CD and OpenBao each show a part, after one [sign-in](sign-in.md). Nothing shows them together. Nothing tells tenants about upgrades, or about versions that go away.

## Proposal
**The hub hands out a summary, and the page only shows it.** The page never asks the hub for anything.

```
hub --every minute, one file per tenant--> a bucket <--reads one file-- the page <--signs in-- a person
```
1. **A small job on the hub** collects what each tenant may know, and writes one file for each tenant into a bucket of its own.
2. **The page** runs somewhere else. It can read that bucket, and nothing more. It has no key to the hub, to a cluster or to any of the tools.
3. **A person signs in** with GitHub through Dex. The page shows the tenants whose `CODEOWNERS` they are in, the same rule as everywhere.
4. **For details it links** to the right place in Grafana, Argo CD and OpenBao, which check the person again.

So a bug in the page can show the wrong summary, at worst. It can't show a secret or a log line, as they are never in the file. When the hub is down, the page still works, and says how old
its facts are.

### What is on it

| | From |
| --- | --- |
| Each service: version, region, healthy or not | Argo CD |
| Copies running, restarts, memory near its limit | The metrics we have |
| What is left of the [day's allowance](alerts.md), and alerts that are on | The same alerts as in Grafana |
| Claims, such as buckets, and whether they are ready | Crossplane |
| Names of secrets that still wait for a value, never the values | OpenBao |
| Notices: upgrades that run or are planned, versions that go away, and what this tenant still uses of them | Git, and the [upgrades](upgrades.md) |
| Cost, split by service | Later, with the first real cloud |

### Kept small
- **One small program and plain pages.** No database, no plugins, no accounts of its own.
- **It doesn't grow buttons.** Changes go through Git. Whoever wants a chart or a log goes to Grafana.
- **The summary has a fixed form,** checked by a test. A new [capability](capabilities.md) says in its form what it adds to it, so the page needs no change.
- **An agent can read the same file,** with the same sign-in.

## Not chosen
- **[Backstage](https://backstage.io):** a toolkit to build a page like this with. Its plugins and upkeep are more than we need. Our services already have its `catalog-info.yaml`, so it stays possible.
- **A page that asks every tool as it is opened:** always up to date, but it needs a key to each, or each has to accept the person's sign-in from it. That makes it worth breaking into, and slow or broken with whatever is.
- **A home page in Grafana:** nothing new to run, but no good place for notices, claims and costs, and it goes away with the hub.

## Tests
- A person sees their own tenants. Another tenant's address, a made-up one, no sign-in and an old one are refused.
- No file has the word of a secret's value, or another tenant's name.
- The page's key can't write to the bucket, and opens nothing on the hub.
- The hub is off: the page answers, and says since when.

## Decisions
- **The hub hands out summaries,** and the page doesn't ask the tools. Facts are up to a minute old, and in return the page is worth nothing to a thief.
- **Only looking, for good.** Changes go through Git.
- **The platform team gets the same page, for all tenants,** as the last step. The same files, all of them.
- **It is built after** the [form for capabilities](capabilities.md) and the first upgrade that runs by itself, because both feed it.

## In steps
1. The summary file and its test, for the example service.
2. The page with sign-in, on the laptop.
3. Notices, from the upgrades.
4. Cost, on the first real cloud.
5. All tenants, for the platform team.

## Done when
The owner of the example service sees within a minute that it is broken, why, and what the platform is about to upgrade, without opening another tool first.
