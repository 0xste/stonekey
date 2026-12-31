# Deliver a service from its own repository

Status: **built,** and the check has run on GitHub. Delivery itself has only been tested without a cluster so far.
It is step 4 of [how tenant repos get deployed](tenant-delivery.md#building-it).

## Goal
A team changes a service in its own GitHub repository. The platform checks the change, and a local cluster runs it. A bad change stops with
the reason on the commit. Nothing on the laptop can be reached from the internet.

## How it works
1. **Push.** A team pushes to the default branch of its repository.
2. **Check.** Every 5 minutes [`tenants.yml`](../../.github/workflows/tenants.yml) looks at each repository the App is installed on. It checks a new commit with
   the same `validate.sh` as on a laptop, and renders it. GitHub can start a timer late when it is busy.
3. **Copy.** Another job, which runs nothing from the tenant, commits the result to the branch `deploy` here. It starts that branch the first time.
4. **Deploy.** Argo CD on the hub pulls the branch. GitHub never calls the hub. The platform's own parts still come from the laptop.
5. **Answer.** The commit gets a check: `stonekey deploy` says it was delivered, or what stopped it. It doesn't say yet whether the service then started: Argo CD does.

Any other branch gets steps 2 and 5 only, and its check is called `stonekey`.

**Which version runs?** Each service's `RENDER_INFO` on the branch `deploy` has two commits: the service's, and the platform's that rendered it. Services need no
version numbers of their own.

**Deliver again:** after a [lock](locks.md) is gone or the platform changed, run the workflow by hand with "again". A change to the platform doesn't do it by itself.

## Turn it on
1. Make the App (below), and install it on the service's repository.
2. `FROM_GITHUB=on make publish-platform`. The hub then deploys what is on GitHub, next to what was rendered on this machine. A service can't be in both: remove it
   from `build/gitops` first.

Publishing without `FROM_GITHUB` doesn't turn it off, as that would remove those services with their buckets. To do that, delete the `github-*`
ApplicationSets on the hub.

## The branch `deploy`
Whoever can write to it decides what runs on the clusters, so protect it with a ruleset: no deletion and no force push. It has only `deploy/clusters/`, laid out like `build/gitops`:

```text
<provider>/<env>/<region>/<cluster>/<org>/<repo>/<service>/   workload, RENDER_INFO, and claims/ for the hub
<provider>/<env>/<region>/<cluster>/_cluster/                 each tenant's setup on that cluster
<provider>/<env>/<region>/_buckets/                           buckets, for the hub
_hub/<hub>/                                                   each tenant's setup on the hub
```

A branch and not a folder on `main`: `main` only takes pull requests, and GitHub doesn't run checks on one that a workflow opens.

**The repository has to use SHA-1,** which is GitHub's default. Argo CD [can't read](https://github.com/argoproj/argo-cd/issues/19462) one made with `--hash-algorithm sha256`.

## Who may do what
Each key does one thing, for one repository where GitHub allows it:

| Key | May | Kept in |
| --- | --- | --- |
| The GitHub App | Read code, write checks and issues, in the repositories it is installed on. Never write code | This repository's Actions secrets, for the check and the answer |
| The workflow's own token | Commit to this repository, for that one run. The job that holds it runs nothing from the tenant, and refuses files that aren't that tenant's | Nowhere, GitHub makes it for each run |
| A deploy key that can only read, if this repository is private. Not built: a public one needs none | Read this repository only | The hub |

## The GitHub App
Everyone who copies Stonekey makes their own, so no one else holds a key to their code. `make github-app` opens GitHub with the settings below
filled in, and needs [`gh`](https://cli.github.com) signed in as someone who may set the repository's secrets. Then choose the repositories it may see.

By hand: Settings, Developer settings, GitHub Apps, New GitHub App.

| Setting | Value |
| --- | --- |
| Webhook | Off. Nothing listens |
| Repository permissions | Contents: read. Checks: write. Issues: write. Metadata: read comes by itself |
| Everything else, and user permissions | None |
| Where it can be installed | Only this account |
| Installed on | The service's repository only |

The command puts the client ID in the Actions variable `STONEKEY_APP_CLIENT_ID` and the private key in the secret `STONEKEY_APP_KEY`, without
showing it or keeping a file. By hand, do the same and delete the downloaded file.

## Decided
- **It starts by itself, on a timer.** GitHub can't tell this repository about a push without something that listens, so the workflow looks for new
  commits every 5 minutes. A button starts it at once. A webhook comes with a real hub. In a private copy each look costs a minute, so make it every 30 there.
- **A public platform repository checks public repositories only.** Its logs and artifacts are public, and would show a private one's name and files.
- **The example's image is public.** It is a hello world. A private image needs a password on every cluster and one for Kyverno: a change of its own,
  needed before the first real private tenant. Signing also puts the names of both repositories in a public log, for good.
- **The owner's other private repositories may call this one's workflows.**
- **Local clusters only, and not production.** That needs a production cluster, and waits for AWS.
- **The output stays in this repository, which is public,** while the only tenants are examples of our own. It moves out before a real one.

## Not in this step
AWS, private images, issues opened by the App, and other people's organisations.

## Done when
On the local cluster, with nothing copied by hand:
- a good change to the example repository runs, and its commit says so;
- a service without limits on what it can reach, one that runs as root and one over its quota are each stopped, with the reason on the commit;
- the same three fail with the same reason from `validate.sh` on a laptop, and the last two are refused by the cluster too;
- the App can't write to any repository.
