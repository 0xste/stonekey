# Deliver a service from its own repository

Status: **built,** and tried from a push to a local cluster.
It is step 4 of [how tenant repos get deployed](tenant-delivery.md#building-it).

## Goal
A team changes a service in its own GitHub repository. The platform checks the change, and a local cluster runs it. A bad change stops with
the reason on the commit. Nothing on the laptop can be reached from the internet.

## How it works
1. **Push.** A team pushes to the default branch of its repository.
2. **Check.** A timer starts [`tenants.yml`](../../.github/workflows/tenants.yml) every hour. To be quicker, press the button on GitHub or use `gh workflow run tenants.yml`. It looks at each repository the App is installed on, checks a new commit with
   the same `validate.sh` as on a laptop, and renders it.
3. **Copy.** Another job, which runs nothing from the tenant, commits the result to the deploy repository,
   which is named after this one: [`stonekey-deploy`](https://github.com/0xste/stonekey-deploy). The CLI it uses was built by a job without any secret, and its SHA-256 is checked first.
4. **Deploy.** Argo CD on the hub pulls that repository. GitHub never calls the hub. The platform's own parts still come from the laptop.
5. **Answer.** The commit gets a check: `stonekey deploy` says it was delivered, or what stopped it. It lists what was delivered, and names what wasn't removed though nobody asks for it any more. It doesn't say yet whether the service then started: Argo CD does.

Any other branch gets steps 2 and 5 only, and its check is called `stonekey`.

**One repository can't hold up the others.** In each run it gets its default branch and up to 10 others checked, out of its first 100, for at most 7 minutes and 50 services. One that can't be read is skipped, and looked at again in the next run.

**Which version runs?** Each service's `RENDER_INFO` in the deploy repository says it, as YAML: `yq .source.commit RENDER_INFO` is the service's commit, and `yq .platform RENDER_INFO` the platform's commit and the [CLI](../../cli/README.md) version that rendered it. Services need no
version numbers of their own.

**A change to the platform** is delivered to every tenant as soon as it is merged, if a render is made from it: the charts, the targets, the inventory or the CLI's version.

**Deliver again:** after a [lock](locks.md) is gone, run the workflow by hand with "again".

**When the platform changes** in a way that matters to a team, the App opens [an issue](change-review.md#built-the-first-version) in its repository, and closes it when the change is there.
It needs the label `announce` in this repository: `gh label create announce --description "Tell tenants about this change"`.

## Turn it on
1. `make deploy-repo` makes the deploy repository, its rules and the bot's key.
2. Make the App (below), and install it on the service's repository.
3. `FROM_GITHUB=on make publish-platform`. The hub then deploys what is on GitHub, next to what was rendered on this machine. A service can't be in both: remove it
   from `build/gitops` first.

Publishing without `FROM_GITHUB` doesn't turn it off, as that would remove those services with their buckets. To do that, delete the `github-*`
ApplicationSets on the hub.

## The deploy repository
Whoever can write to it decides what runs on the clusters. So:
- **Only the bot can push,** and only to `main`: its key can't make other branches or tags. People, admins too, need a pull request: to add or remove a [`LOCK`](locks.md), or in an emergency.
- **Nobody can rewrite or delete its history,** which is the list of every deploy.
- **Nothing runs there:** Actions are off. Outsiders can read it, but can't open pull requests.
- **To replace the bot's key,** run `make deploy-repo` again. The old one stops working.

GitHub doesn't sign the bot's commits, so they show as unverified. What counts is that nothing else can push.

It is laid out like `build/gitops`:

```text
clusters/<provider>/<env>/<region>/<cluster>/<org>/<repo>/<service>/   workload, RENDER_INFO, and claims/ for the hub
clusters/<provider>/<env>/<region>/<cluster>/_cluster/                 each tenant's setup on that cluster
clusters/<provider>/<env>/<region>/_buckets/                           buckets, for the hub
clusters/<provider>/<env>/<region>/<cluster>/_databases/               databases, for the hub
clusters/_hub/<hub>/                                                   each tenant's setup on the hub
```

**This repository and the deploy repository have to use SHA-1,** which is GitHub's default. Argo CD [can't read](https://github.com/argoproj/argo-cd/issues/19462) one made with
`--hash-algorithm sha256`. This one because a real hub will read the platform from it.

## Who may do what
Each key does one thing, for one repository where GitHub allows it:

| Key | May | Kept in |
| --- | --- | --- |
| The GitHub App | Read code, write checks and issues, in the repositories it is installed on. Never write code | This repository's Actions secrets, to find and fetch new commits, to answer and to write issues. The job that reads a tenant's files, or renders a change that isn't merged, never has it |
| The bot's deploy key | Push to the deploy repository, and nothing else. The job that holds it runs nothing from the tenant, and refuses files that aren't that tenant's. A tenant's setup (its namespace, rights, owners and network rules) decides what the tenant may do, so this job makes those files again and refuses any that differ. The hub and the clusters [check them too](tenant-setups.md) | This repository's Actions environment `deploy`, which only workflows on `main` can use |
| None | Read the deploy repository, while it is public | The hub |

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
| Installed on | The services' repositories only. Not this one, and not the deploy repository |

The command puts the client ID in the Actions variable `STONEKEY_APP_CLIENT_ID` and the private key in the secret `STONEKEY_APP_KEY`, without
showing it or keeping a file. By hand, do the same and delete the downloaded file.

## Decided
- **Nobody has to start it.** A change to the platform starts it, and a timer looks for what teams merged, as GitHub can't tell this repository about a push without something that listens. GitHub may start a timer late or leave one out.
  In the hours it was on in the first two days of this repository it didn't once, which [others with a new one](https://github.com/orgs/community/discussions/203822) see too. So the button stays.
- **The end state is event driven.** A push starts its own delivery, with nobody and no timer in between. The App sends the event to a small receiver, which starts the same workflow for that commit. It comes with the first real
  hub, and runs outside it, because nothing on a hub can be reached from the internet.
- **A public platform repository checks public repositories only.** Its logs and artifacts are public, and would show a private one's name and files.
- **The example's image is public.** It is a hello world. A private image needs a password on every cluster and one for Kyverno: a change of its own,
  needed before the first real private tenant. Signing also puts the names of both repositories in a public log, for good.
- **The owner's other private repositories may call this one's workflows.**
- **Local clusters only, and not production.** That needs a production cluster, and waits for AWS.
- **The deploy repository is public** while the only tenants are examples of our own, as it shows their settings. It becomes private before a real one. Not built
  yet: the check job and the hub then need a key to read it.

## Not in this step
AWS, private images, and other people's organisations.

## Done when
On the local cluster, with nothing copied by hand:
- a good change to the example repository runs, and its commit says so;
- a service without limits on what it can reach, one that runs as root and one over its quota are each stopped, with the reason on the commit;
- the same three fail with the same reason from `validate.sh` on a laptop, and the last two are refused by the cluster too;
- the App can't write to any repository, and only the bot can push to the deploy repository.
