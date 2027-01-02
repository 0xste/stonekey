# Spec: anyone can add a kind of claim, and nobody can weaken the platform

Status: **agreed, and started.** Built: [the form](#the-form), [the fast check](#the-fast-check) and `make claim`. Bucket has moved. The rest isn't built.

## Goal
An engineer with an AI agent can add something new for tenants, such as Postgres or a queue, by changing the claim APIs and the Helm chart themselves. That goes fast,
because machines check the guarantees. Other tenants notice nothing.

Writing the code has become the cheap part. Trusting it is what takes time, so **what we build is the check, not the code**.

**Uniform before special.** A claim offers what all its platforms can do, and nothing that only one has. That costs features. In return a tenant's service works the same
everywhere, and can move.

## What a kind of claim is
One folder, `claims/<name>/`, with everything about it:

| File | What it says |
| --- | --- |
| `form.yaml` | The answers below, and its owners |
| `definition.yaml` | What a tenant can ask for |
| one composition per platform | How each platform gives it. What it makes for itself, such as the bucket behind a claim, has its own definition and compositions in a folder inside |
| `examples/` | The smallest claim, and one with everything set. The checks use them |

`Bucket` has moved into this form, and `Secret` is next. If they don't fit, the form is wrong.

## Every kind of claim answers these
Each is **supported**, with a check that proves it, or **not applicable**, with a reason that tenants can read. Until there is a check it is **not proven yet**, and the
kind of claim can't be stable. Leaving one out fails the checks.

| | The question | The check |
| --- | --- | --- |
| Isolation | Can one tenant see, change, slow down or fill up another's? | Two tenants claim it, and each tries to get at the other's |
| Security | Who can use it, with which rights, over what connection? Are there stored keys? | Its cloud rights are compared with what it declares. Anything wider fails |
| Compliance | Which control does it meet, and where is the evidence? | Encryption, access and the audit trail are read back from the running thing, and kept with the date and commit |
| Recovery | How much can be lost, and how long until it is back? | Data is written, the thing is lost and restored, and the data compared |
| Geo | What happens when a region is lost, and may data leave its region? | The region is taken away, and the declared behaviour has to follow |
| Removal | What happens to the data when the claim, or the whole kind, goes? | Both are removed. **Removing the claim ends the access at once and deletes no data.** [A job cleans up later](unclaimed.md), on the same schedule for every kind of claim. Removing a whole kind never deletes a tenant's data |
| Cost | What makes it expensive, and what is the limit? | A claim over the limit is refused |

This helps with SOC 2, but doesn't give it: that takes an auditor, and rules for people as well.

### The form
`claims/<name>/form.yaml`, checked by `make check-claim NAME=<name>`. [Bucket's](../../claims/bucket/form.yaml) is the example, and
[the schema](../../platform/claims/form.schema.json) has every field. Besides the answers:

| Field | What it says |
| --- | --- |
| `stage`, `owners` | `experimental` or `stable`, and who helps when it breaks |
| `notInProduction` | Why production refuses it, as a sentence that teams read. Every experimental kind needs it |
| `platforms` | Each provider it works on, what it builds on there, and why if the platform didn't have it already |
| `differences` | What a tenant gets on one platform and not on another |
| `makes`, `rights` | Every kind of object it may make, and every right it may give |

An answer is one of three:
- **`supported`,** with a `check`: a file, and the name of a check in it. Both have to exist.
- **`notApplicable`,** with the reason.
- **`notProven`,** with what is missing. It is allowed, because an honest gap is worth more than a hopeful yes, but **not in a stable kind of claim.**

### The fast check
`make check-claim NAME=<name>` needs no cluster and no container, and takes about 20 seconds. Its messages say what to change. It refuses:
- **A form that isn't complete,** and an example that isn't valid or doesn't set every field.
- **A platform it names but can't be rendered for.** The examples go through the same renderer as a tenant's claims, for one cluster of each provider, storage and environment.
- **A kind of object, or a right, that the form doesn't declare,** and one it declares but never makes. Rights are compared by who gets them, what they may do, and on what.
- **Anything written outside the tenant's namespace** on a cluster, and its namespace for this kind.
- **A setting that changes nothing on one of its platforms.**
- **What it can't read:** another kind that gives rights, a condition, or a composition that isn't one Go template. The maintainers then extend the check first.

What it can't see:
- **What a template does for special cases,** beyond the kinds it names. Only an [identity per kind of claim](#what-keeps-it-safe) stops that.
- **A feature that nobody asked for,** which only one platform gives, such as old versions of a bucket's files. Those go in `differences`.
- **Whether a required setting does something,** as it can't be left out to compare.
- **Whether Crossplane accepts it.** `make test-crossplane` does that for Bucket, Secret and Postgres, in containers. A new kind of claim has to be added there by hand.

## Conventions
The same for every kind of claim, so that a team that knows one knows them all.

| | |
| --- | --- |
| Ownership | A claim belongs to one service. Others go through that service's API |
| What a service gets | A ConfigMap `<claim>-<kind>`, such as `assets-bucket`. Its variables have the names that the usual tools read, such as `PGHOST` |
| Credentials | Never in the ConfigMap. They are files in the pod's memory, and a variable says where |
| Cloud names | Readable, and with a code that keeps them unique, as buckets have |
| Fields | Only those that pass the questions below. Otherwise the platform decides. Without a value it is the smallest |
| What runs on a cluster | In a namespace for that team and that kind, `<org>--<repo>--<kind>`. So its operator has no rights in the team's own namespace, or over another kind |
| Removal | The access ends and the data stays. Claiming it again brings it back |
| Limits | For each team and environment, in `platform/inventory/quotas.yaml` |
| A new kind | Is experimental, and production refuses it, until every question above has a check |

**Names are checked when a team is new,** against the list of kinds that get a namespace on the cluster:
- **No clash.** A repository with `--` in its name is refused, so none can be called `shop--postgres`. The cluster's rules refuse it too.
- **Room for every kind.** With the longest ending on the list, a name has to fit in Kubernetes' 63 characters. With `--postgres` that leaves 53 for `<org>--<repo>`. A team that is already
  there keeps its name. If it is too long, only the claim is refused, with the reason.
- **A new kind** is added to the list with its form, and one whose name doesn't fit the teams there are is refused.

**A field has to pass three questions:**
1. Can a team answer it without knowing which cloud it is on?
2. Does it mean the same everywhere?
3. Would two teams answer it differently?

**Not true yet:** buckets have no limit, and production takes them although they are experimental.

## Where platforms may differ in safety
Some platforms can't do what others can: self-hosted storage has no setting for encryption. That is allowed, with two limits:
- **Tenants see it before they choose,** in `differences`.
- **Keeping tenants apart is the same everywhere,** and so is what a claim can ask for. A platform that can't do that doesn't get it.

## What to build on
In this order. Taking a later one needs the reason in the spec.
1. **What the platform supports already.** Can a claim, the chart or an add-on we run do it?
2. **The cloud's managed service.** Somebody else patches it, backs it up and gets up at night.
3. **A [graduated CNCF project](https://www.cncf.io/projects/),** where there is no managed service, such as on self-hosted clusters. It has to give tenants the same as the managed one.
4. **Another project,** in the CNCF or not, if it is clearly the better one. The maintainers decide, on its licence, who is behind it, how often it is released and how we would leave it.

## Stages

| | Experimental | Stable |
| --- | --- | --- |
| Where | Development only, for tenants that ask for it | Everywhere |
| Proven end to end on | One platform, local counts | Two, and at least one is a real cloud |
| Who approves | Green checks and one maintainer | The maintainers |
| Who gets called at night | Nobody. Its owners, by day | **The maintainers.** Accepting it means accepting that |
| How long | Three months, then it becomes stable or goes, and its tenants hear that from the start | Until the maintainers stop it: no new claims, a year's notice, and a way to move the data out |
| Changing the API | Any time | Only so that existing claims keep working |

**New cloud rights always need the maintainers,** at any stage. So does anything that changes this list, or the checks.

Because the maintainers get the call, they can say no to something that passes every check. They need a runbook, a dashboard and an alert first, and its owners for help.

**Bucket is the exception:** it is `experimental` and offered everywhere, because it was there before the form. It stays so until it is proven on a real cloud.

## The path
1. **One page.** The agent drafts it: the answers above, what it builds on, and why. A person agrees before there is code.
2. **`make claim NAME=<name>`** writes the folder, with every answer still open, so the checks fail from the start. The definition, compositions and examples are for the agent to write.
3. **`make check-claim NAME=<name>`** runs everything that needs no cluster, for this kind of claim only. An agent runs it after every change, so it has to take less than a minute.
4. **`make prove-claim NAME=<name>`** runs the checks above on a throwaway cluster that the [hub makes](clusters.md), and deletes it.
5. **A pull request** shows what was proven, where, at which commit. A checklist that is ticked by hand counts for nothing.

## What keeps it safe
- **The checks don't belong to the contributor.** They are in a folder of their own that only maintainers can change, and run from `main`, not from the pull request. An agent that can
  change the test will.
- **A kind of claim can only make what it declares.** The kinds of cloud objects and the rights are listed in `form.yaml`. Crossplane gets an identity per kind of claim with
  those rights and no others.
- **One can be switched off alone.** Nothing new is made then, and what exists stays with its data.
- **Nothing it does can hold up the hub.** Each is installed as an Argo CD application of its own.
- **The chart stays one chart.** A kind of claim can add values under its own name, and never change another's or a default.

## Precedent
- [Kubernetes' stages](https://kubernetes.io/docs/reference/command-line-tools-reference/feature-gates/): alpha is off by default and may change at any time. Its
  [deprecation policy](https://kubernetes.io/docs/reference/using-api/deprecation-policy/) says what stable promises.
- [Kubernetes' production readiness review](https://github.com/kubernetes/community/blob/main/sig-architecture/production-readiness.md): questions about running a feature, answered before it ships.
- [Certified Kubernetes](https://github.com/cncf/k8s-conformance): one set of tests that nobody can adapt to their own product, and public results.
- [Crossplane's uptest](https://github.com/crossplane/uptest): end to end tests made from the example claims. To look at before we write our own.
- [AGENTS.md](https://agents.md): one place for what an agent has to know. We have [ours](../../AGENTS.md).

## What stands in the way today
- **No real cloud has been tried,** so nothing can be stable yet, buckets included.
- **GitHub's runners are on hold.** Until they are back a maintainer runs the checks, which is the slow part this is meant to remove.
- **All our tests together take about 9 minutes,** and the ones on a cluster need 12 GB of memory. An agent needs the part for its own kind of claim, quickly.
- **One identity makes everything.** Crossplane has the same rights for every kind of claim.

## Order
1. The form and the fast checks, with buckets and secrets moved into it.
2. The checks on a cluster: isolation, removal, recovery, then geo.
3. An identity per kind of claim, and switching one off.
4. **The real test, once the rest is finished: an agent adds Postgres** with only the docs and the checks. Every place it gets stuck is a fault in the path, not in the agent.
5. A real cloud, and with it the first stable kind of claim.

## A real cloud, and what is free
Looked up on 30 December 2026. We haven't tried any of these offers.

| | New customers get | The cluster itself | For us |
| --- | --- | --- | --- |
| Google | [$300 for 90 days](https://docs.cloud.google.com/free/docs/free-cloud-features). Only if you never paid for Google Cloud, Maps or Firebase. No quota increases | [One zonal or Autopilot cluster's fee is free](https://cloud.google.com/kubernetes-engine/pricing) every month, also after the trial | Clusters wait for Cluster API's support, which is experimental |
| AWS | [$100, and up to $100 more](https://aws.amazon.com/free/), for six months at most | [$0.10 an hour](https://aws.amazon.com/eks/pricing/). Whether the free plan includes EKS isn't clear | Cluster API's support is stable, and bucket access is built |
| Azure | [$200 for 30 days](https://azure.microsoft.com/en-us/pricing/purchase-options/azure-account) | [Free](https://azure.microsoft.com/en-us/pricing/free-services) | Nothing of ours supports it yet |

- **Machines, disks and traffic always cost money** once the credit is gone. So each run makes what it needs, and deletes it.
- **The clock starts when the account is made.** So the tests on a cloud are finished first, as far as they can be without one.
- Later, AWS has [credits for open source projects](https://aws.amazon.com/blogs/opensource/aws-cloud-credits-for-open-source-projects-affirming-our-commitment) with a recognised licence. This repository would have to be public.

**AWS goes first.** It is what our clusters and buckets are closest to, and six months is the longest trial. An account with a spending limit, used for a change to stable and
once a week. It is opened only when the tests for it are ready. To check before that: whether the free plan includes EKS.

## Done when
An agent that has only this repository adds a kind of claim to experimental with one maintainer's review, and one that breaks isolation on purpose is stopped by the checks and not by a person.
