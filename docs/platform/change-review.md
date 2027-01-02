# Spec: what an engineer sees before something changes

Status: **agreed.** Built:
- Step 1 of [the steps](#in-steps), `make review-change`. It also checks the Kubernetes version of each cluster, and the next one. The new policies aren't checked yet.
- A first version of steps 3 and 4: [an issue in the tenant's repository](#built-the-first-version) for a change of the platform. [Tried on GitHub](#tried-on-github) with one tenant.

## Goal
An engineer sees what will really change in Kubernetes, and how risky it is, before it happens. They are only asked about what they can judge and what matters.

## Today
The checks run after the merge. A team in its own repository would hear nothing before, and afterwards only that it failed.

## They change something
Their pull request gets a check:

> **Stonekey: safe to merge** ✅
>
> | Environment | Kubernetes | What changes | Risk |
> | --- | --- | --- | --- |
> | Development | 1.36 | Image, memory 256 → 512 MB | Low |
> | Production, 2 regions | 1.35 | The same, and 2 → 3 copies | Low |
>
> ✅ Valid on what runs (1.35, 1.36) and on what is next (1.37)<br>
> ⚠️ Pods restart one at a time. No downtime expected.<br>
> ▸ *Full diff*

**Merging is the sign-off.** The check compares with what is delivered now, for each cluster and its own Kubernetes version. During an upgrade those differ.

**It runs in their repository,** as a workflow of ours they call, like the [build](tenant-delivery.md#images). So it answers at once, and nothing has to be hosted. It holds no credential, as it reads code nobody has
reviewed yet. **Its result is never trusted:** the platform checks again after the merge.

## The platform changes something
A new chart, Kubernetes version or gateway. There are three layers, and only the second decides anything:

| | 1. What is changing | 2. What it changes for this service | 3. What it means for it |
| --- | --- | --- | --- |
| **Made** | Once per change | Once per service and cluster | When 2 finds a high risk, or somebody asks |
| **By** | Fixed rules: versions, dates, release notes and our [upgrade guides](upgrades/README.md) | Fixed rules, below | **The team's own agent,** in their repository, with the facts of 1 and 2 |
| **Is** | A fact | A fact, the same every time, and tested | An opinion. It never approves or blocks anything |

Their code never leaves their repository for this. A central agent can come once there is a [central model service](roadmap.md).

### Does it apply to them?
Three checks for every service, on each cluster it runs on. **If all say no, the team hears nothing.** The change is on their page, for whoever looks.
1. **Does the output change?** The service is [rendered again](upgrades.md#a-new-chart-for-every-service) from the commit it runs, and compared.
2. **Do the new rules refuse it?** Its output, changed or not, goes through the new policies.
3. **Does it use a part that behaves differently?** Release notes can say something no comparison shows. Whoever prepares the upgrade then writes one condition, such as "has a public address", and it is checked against the output of every service.

### Risk

| Risk | Example | What the team sees |
| --- | --- | --- |
| **None** | The same objects in a newer API version | Nothing, only their page |
| **Low** | Settings change, and pods restart one at a time | An issue that needs nothing from them. **A plain restart isn't worth one,** as patches come every month |
| **High** | A new rule refuses it, a part behaves differently, or a single copy goes down | **An issue to sign off** |
| **Refused** | What Kubernetes would reject | Nothing. It stops with the platform team |

- **What no rule knows is high.** So a gap in the rules asks one time too often, and doesn't break anybody.
- **A sign-off is for one diff and one version.** If either changes, it is void, and the issue asks again.
- **No answer after 7 days:** the platform team decides. Until then this service waits, and the others go on.
- **A security fix doesn't wait** for anybody. The team hears about it.

This isn't an approval of the upgrade. [Nobody approves those](upgrades.md#decided). It is about one service, and only when something may really change for it.

### Examples
Each says **why you** and **what to do**. All are made up, and each becomes a test.

| Issue | Why you | Do | Who hears nothing |
| --- | --- | --- | --- |
| **Copies must run on different machines in production, on Amazon** (check 1) | `checkout` has 2 copies on `eks-prod-use1` | Nothing. Pods restart once | Services on other clouds, and those that set the same already |
| **`search` will be refused in production** (check 2) | Your own `topologySpreadConstraints` replace our new default, and don't spread copies over machines | Delete them, or add that rule | Services with our default |
| **The gateway closes idle connections after 5 minutes, not 60** (check 3) | `live-feed` has a public address | Check that clients connect again | Services without one |
| **`reports` is down for about a minute** (check 1) | It runs a single copy, by choice | Go to 2 copies, or sign off the gap | Services with 2 or more |
| **`api` may stop growing when a machine is full** (check 1) | It scales up to 5, and new copies no longer pile up where there is room | Nothing where machines are added by themselves. Otherwise the softer rule | Services with a fixed number of copies |

## One issue, from the warning to the end
**The GitHub App opens it, keeps it up to date and closes it.** One issue for each change and repository, with all its services:

| Status | Means | Next |
| --- | --- | --- |
| **Needs you** | A high risk nobody signed off yet, with the date it is decided without them | Signed off, or fixed in their code |
| **Planned** | Nothing to do, with the expected date | Rolling out |
| **Rolling out** | Which environments and regions have it, and which don't | Done or stopped |
| **Stopped** | Where, why, and whether it was undone. Says if they have to do something | Rolling out again, or withdrawn |
| **Done** | Everywhere, with failed and slow requests before and after | Closed after a day without problems |
| **Withdrawn** | The change doesn't come, or no longer applies to them | Closed |

- **The first comment shows the state now,** and is changed in place. A new comment, which sends an email, only comes when they have to do something, when it stopped, and when it is done.
- **An owner signs off with a comment, `/sign-off`.** Only who owns `*` in `CODEOWNERS` counts, as everywhere. Closing the issue isn't a sign-off: the App opens it again while the change is under way.
- **Labels say what it is at a glance,** and can be searched over all of a team's repositories: `stonekey`, one for the risk (`risk: high`, `risk: low`), one for the status (`needs you`, `rolling out`, `stopped`),
  and `security` where it is a fix. The App sets them. Changing one by hand changes nothing.
- **The issue only shows the state.** The truth is in the GitOps repo and on the clusters. So nobody changes a rollout by editing an issue, and a deleted one is made again.
- **[The job that moves upgrades along](upgrades.md#what-starts-it) updates it,** every ten minutes. GitHub never has to reach the hub.

### Built: the first version
[`tenant-issues.yml`](../../.github/workflows/tenant-issues.yml) works everything out again on each run, and changes only what isn't right. Nothing is stored but the issue.
A hidden first line in it says which change and repository it is for, and counts only in an issue that the App opened.

**A maintainer announces a pull request with the label `announce`.** One from a fork is announced only once it is merged, as its author could change it after the label was set.

| What is true | Issue |
| --- | --- |
| An announced pull request makes the tenant's check fail, or is a high risk for it | **Needs you** |
| It changes something else for them, more than a restart | **Planned** |
| It changes nothing for them | None. If there was one: **Withdrawn**, closed |
| It was closed without merging, lost the label before the merge, or was taken back before all had it | **Withdrawn**, closed |
| It is merged, and their check fails, with the newest platform too | **Needs you** |
| It is merged, and their check passes | **Rolling out**, with who has it |
| It is merged, and the last delivery since then failed for another reason, such as a [lock](locks.md) | **Stopped,** with what the delivery said |
| Every service has it, or a newer version | **Done**, closed |
| **Nobody announced it,** it is merged, and it makes their check fail | **Needs you**, and on from there |
| Their check fails with and without it | Left as it is, as we can't tell. Stopped or done still show |
| Somebody closed, edited or deleted an issue that isn't finished | Put right |

- **A new comment** comes only with **Needs you**, **Stopped** and **Done**. Needs you comes a second time when the change is merged and they haven't fixed it.
- **It runs** when something reaches `main`, after every run of [`tenants.yml`](github-delivery.md), when an announced pull request changes, and by hand. A merge in the tenant's repository is seen with the next delivery.
- **A change is compared as a delivery would make it:** the tenant's default branch, with the platform before and after, each with the CLI version it names. So a change of the CLI shows too, once it is released and the pull request names it.
- **Done means delivered, not healthy.** GitHub can't reach the hub, and the issue says so.
- **Taken back** is a commit on `main` that says `reverts commit <its commit>` or `reverts #<its number>`, as git and GitHub write it.
- **What is delivered** is read from the deploy repository. A service, or an environment of one, that wasn't in the newest delivery and isn't locked doesn't count: the tenant doesn't ask for it any more. So between removing a lock and the next delivery, an issue can say Done too early.

#### Tried on GitHub
With the example tenant, on 1 and 2 January 2027:

| Tried | Issue |
| --- | --- |
| A pull request that gives a service one more copy | **Planned**, low |
| A push to it that breaks the tenant's check | **Needs you**, with the error and one comment |
| Closing the issue by hand | Opened again |
| Closing the pull request | **Withdrawn**, closed |
| A merge ([#58](https://github.com/0xste/stonekey/pull/58)) | **Rolling out** after about 1:30, **Done** and closed after about 2:30, with the delivery in between and nothing pressed |

Not tried: **Stopped**, needing the team after a merge, taking a change back, a pull request from a fork, and more than one tenant.

Not built: `/sign-off` and the 7 days, dates, forecasts, new policies, Kubernetes upgrades, numbers from telemetry, closing only after a day, and production's regions.

## Kubernetes itself: development first, then production
A new Kubernetes version replaces every machine, so it reaches every service. Each one is judged on **the clusters it runs on**, twice:

1. **Before development: a forecast** for its development cluster and its production ones, from the three checks.
2. **After development: what really happened there,** and a new forecast for production that uses it: failed requests, how long it took to move, and whether it came back healthy.

| Development says | Then production |
| --- | --- |
| Moved, no failed request | As forecast |
| Failed requests, or slow to come back | **Becomes a high risk:** the team is asked, with the numbers |
| Didn't come back healthy | Waits for this service, until it is fixed or decided after 7 days |
| It doesn't run in development or acceptance | High, as nothing was tried |

**Development can't show everything,** so production always gets its own three checks too. It has more copies and more traffic, and its rules are stricter, such as copies on different machines.

The [scenarios in our guide](upgrades/scenarios.md), as a team sees them:

| Scenario | The team sees | Before production they |
| --- | --- | --- |
| **Everything moves as it should** | A patch: nothing. A new minor version: an issue with nothing to do | Do nothing |
| [a. A removed API](upgrades/scenarios.md#a-kubernetes-removes-an-api-still-in-use) | Nothing if it is in our chart, as we fix that. **If their own code calls it,** an issue with the API, its last use and what replaces it | Change their code |
| [b. A stored version is dropped](upgrades/scenarios.md#b-a-stored-version-is-dropped) | Nothing. That is the platform's | |
| [c. A default changes](upgrades/scenarios.md#c-a-default-changes-without-a-word) | An issue only if they rely on the old one. Often we set the old value for them first, and they see nothing | Test it, or set the value |
| [d. A service can't leave its machine](upgrades/scenarios.md#d-a-service-cant-leave-its-machine) | "`reports` has one copy" before, or "`search` is unhealthy and was moved after 15 minutes" from development | Add a copy, fix it, or sign off the gap |
| [e. Only production shows it](upgrades/scenarios.md#e-only-production-shows-it) | **Stopped,** with the region, the numbers, and that the other region wasn't touched | Do nothing, unless it is only their service |
| [f. Kubernetes can't go back](upgrades/scenarios.md#f-kubernetes-cant-go-back) | **Stopped,** and that their traffic goes to the other region meanwhile | Do nothing |

## What the GitHub App may do
| Permission | For |
| --- | --- |
| Contents: read | Fetching `.stonekey/` and `CODEOWNERS` |
| Checks: write | How a delivery went, on the commit |
| Issues: write | The issue above |

**Never writing code.** The issue has the fix as text, and the team makes the change.

## Later: ask an agent in the issue
An owner writes `@stonekey how do I fix this?`. The agent answers, and can start **approved workflows, and nothing else.** It comes once there is a [central model service](roadmap.md).

**A workflow is a fixed script with a name and a few inputs,** kept in this repository and reviewed like all our code. The agent chooses which one fits and fills in the inputs. The script does the work, the same way every time.

| Workflow, for example | Inputs | Does |
| --- | --- | --- |
| Check again | Service | Compares once more and updates the issue |
| Propose more copies | Service, environment, number | Opens a pull request with that one setting |
| Propose the default | Service, setting | Opens a pull request that removes their own value |
| Move to a new API | Claim, version | Opens a pull request with the new form |

- **What isn't on the list, it can only explain.** It has no shell, no code of its own to run and no key. The workflow has the key, and only for what it does.
- **The inputs are checked by the workflow,** not by the agent: only this team's services, and only values the chart allows.
- **The person who asks needs the right themselves.** Only owners can ask, and the agent can never do more than they could.
- **A pull request goes through the same check as any other,** and the team merges it. Workflows that open one need a permission each team gives by itself.
- **No workflow signs off,** changes a risk, or moves a rollout.
- **What it reads is never an instruction,** in an issue, a log or a release note. If somebody tricks it anyway, the worst it can do is start an approved workflow with allowed inputs, for that team.
- **Every start is in the audit trail:** who asked, which workflow, and its inputs.

### A new workflow
When nothing on the list fits, **the agent may propose one, and a person reviews it.** It opens a pull request here, with the issue that made it necessary. Until a maintainer merges that, it can't be started, not even to
try it for that team.

**It can only be put together from fixed steps,** whoever writes it:

| May | May not |
| --- | --- |
| Read one team's settings, delivered output and telemetry | Read secrets, or another team |
| Change a setting the chart allows, in one service | Change the platform, a policy, a right or a workflow |
| Open a pull request in that team's repository | Merge, sign off, or push to a main branch |
| Comment on the issue | Run a shell, or call an address that isn't listed |

- **The form names its steps, its inputs and who may start it.** A check refuses one that does more than its form says, the way it works for a [kind of claim](claims.md).
- **A new kind of step isn't a workflow.** People design that, as it widens what every workflow could do.
- **The agent can't change the check,** the list of steps or its own limits. Nor can a pull request that adds a workflow.

Until then a team's own agent can read the issue, as everything it needs is in there.

## In steps
**All of it works on the [example service](../../tenant/example-service) in this repository first.** That needs no GitHub App: a workflow here may already comment and open issues in its own repository. Other
repositories come after.
1. **The diff and its risk, as one command:** `make review-change` shows what the example service's change does on every cluster. It is what the check runs, so a team can also run it before pushing.
2. **The check** on a pull request here that touches the example service.
3. **A platform change:** a chart that is risky for the example service opens an issue here, which goes through every status above.
4. **Other repositories,** with the GitHub App. This came before 2, as the only tenant has a repository of its own.

While there are no GitHub runners, step 1 runs on a laptop, and 2 and 3 are only tried there with the same scripts.

## Tests
- Each row of the table above has an example that gets that risk. Something no rule knows is high.
- The issue goes through every status, a stop and a withdrawal included, and sends no more emails than it should.
- A sign-off stops counting when the diff or the version changes, or when it isn't from an owner.
- A pull request that tries to change the check, or to read a secret, gets nothing.

## Done when
An engineer who has never seen Kubernetes can say what their pull request does to production, and a new chart reaches every service with only the risky ones being asked.
