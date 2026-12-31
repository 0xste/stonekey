# Spec: deliver a service from its own repository

Status: **agreed.** Built, but never run on GitHub: the check and its answer on the commit, started with a button
([`tenants.yml`](../../.github/workflows/tenants.yml)). The timer comes once it has worked there. Delivering is next. It is step 4 of [how tenant repos get deployed](tenant-delivery.md#building-it).

## Goal
A team changes a service in its own GitHub repository. The platform checks the change, and a local cluster runs it. A bad change stops with
the reason on the commit. Nothing on the laptop can be reached from the internet.

## What works already
All of it, but only for the example service inside this repository, and no hub reads the result: checking, rendering, signing
images, and a bot that commits the output, which nothing from the tenant can reach.

## Proposal
Two repositories: the service and this one. The rendered output stays in `deploy/` here
([decision 12](../decisions/0012-one-repository.md)), where only the bot writes.

1. **Build.** The service's repository calls our build workflow. It builds and signs the image.
2. **Check.** Our workflow, here, reads the service's `deploy/` and `CODEOWNERS` at one commit and runs the same
   `validate.sh` as on a laptop. It adds our [cluster policies](kyverno.md), which so far only run on the cluster.
3. **Copy.** A separate job, which never sees the tenant's files as code, commits the output to `deploy/`.
4. **Deploy.** Argo CD on the hub pulls `deploy/`. GitHub never calls the hub. The platform's own parts still come from the laptop.
5. **Answer.** The commit in the service's repository gets a check: passed, or which rule stopped it and how to fix it.

A pull request gets steps 2 and 5 only.

## Who may do what
Each key does one thing, for one repository where GitHub allows it:

| Key | May | Kept in |
| --- | --- | --- |
| The GitHub App | Read code, write checks and issues, in the repositories it is installed on. Never write code | This repository's Actions secrets, for the check and the answer |
| The workflow's own token | Commit to this repository, for that one run. The job that holds it runs nothing from the tenant, and refuses files outside `deploy/` | Nowhere, GitHub makes it for each run |
| A deploy key that can only read | Read this repository only | The hub |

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
  commits: every 30 minutes while this repository is private, because each look costs a minute, and every 5 once it is public and they are
  free. A button starts it at once. A webhook comes with a real hub.
- **A public platform repository checks public repositories only.** Its logs and artifacts are public, and would show a private one's name and files.
- **The example's image is public.** It is a hello world. A private image needs a password on every cluster and one for Kyverno: a change of its own,
  needed before the first real private tenant. Signing also puts the names of both repositories in a public log, for good.
- **The owner's other private repositories may call this one's workflows.**
- **`local-acceptance-1` only.** Production needs a production cluster, and waits for AWS.
- **`deploy/` stays here, also when this repository becomes public,** while the only tenants are examples of our own. It moves out before a real one.

## Not in this step
AWS, private images, issues opened by the App, and other people's organisations.

## Done when
On the local cluster, with nothing copied by hand:
- a good change to the example repository runs, and its commit says so;
- a service without limits on what it can reach, one that runs as root and one over its quota are each stopped, with the reason on the commit;
- the same three fail with the same reason from `validate.sh` on a laptop, and the last two are refused by the cluster too;
- the App can't write to any repository, and the key on the hub can't push.
