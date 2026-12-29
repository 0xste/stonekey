# Spec: one sign-in for the platform

Status: **partly built**, on the local hub: signing in to OpenBao, Argo CD and Grafana through Dex, as made-up people,
with access from the tenant's `CODEOWNERS`. A laptop can [add real GitHub accounts](local.md#signing-in-with-the-real-github). Not yet: a service's own owners in Argo CD, read
access there for other owners, the daily check, and asking GitHub which owners are still valid.

## Goal
People sign in once, with GitHub, to Argo CD, Grafana and OpenBao, and see only their own tenant. Platform admins also get the traffic map.

## Proposal
**[Dex](https://dexidp.io/)** on each hub, between GitHub and the three tools. They speak OpenID Connect (OIDC), the
common standard, so Dex can be replaced without touching them.

## Compared

| | Licence | To run | Fit |
| --- | --- | --- | --- |
| **Dex** | Apache 2.0 | One small service, keeps its data in Kubernetes | Passes sign-in on to GitHub; no user accounts of its own |
| **Keycloak** | Apache 2.0 | A database, and [about 1.3 GB of memory](https://www.keycloak.org/high-availability/single-cluster/concepts-memory-and-cpu-sizing) | Everything, including its own users. More than we need |
| **Authelia** | Apache 2.0 | A small service | Aimed at its own user list, not at passing sign-in to GitHub |
| **Ory Hydra and Kratos** | Apache 2.0 | Two services, a database, and a login page we would write | A toolkit for building your own |
| **Pocket ID** | BSD 2-Clause | A small service | Passkeys for its own users |
| **authentik** | MIT, with paid parts | A database | Like Keycloak |
| **Logto** | MPL 2.0 | A database | Sign-in for your own product's customers |
| **Zitadel** | AGPL 3.0 | A database | Like Keycloak, with the strictest licence here |
| **Clerk** | Closed, hosted only | Nothing | Sign-in for your own product's customers. [Can act as a provider](https://clerk.com/docs/guides/configure/auth-strategies/oauth/single-sign-on), but the platform's own access would depend on it |

BSD and Apache 2.0 are the most permissive. Dex can also pass sign-in to another OIDC provider, Clerk or Keycloak
included, so choosing it closes no doors.

## Who sees which tenant
Dex learns a person's GitHub name and teams, **not** which repositories they can write to. The tenant's own
[`CODEOWNERS`](https://docs.github.com/en/repositories/managing-your-repositorys-settings-and-features/customizing-your-repository/about-code-owners)
file fills that gap, so there is no second list to keep:

| Owner of | Gets, for this one tenant |
| --- | --- |
| `*`, written exactly like that | **Full access:** see everything, enter and change secrets, restart and re-sync in Argo CD |
| a service's folder, written as `/payments/` | **The same, for that service only** |
| anything else | **Read:** applications, logs, metrics and traces. Secret names, never their values |

Access to secrets is a deliberate grant, so it is never worked out from other lines: without a `*` line nobody has full
access, and patterns like `/services/*/` or `/payments/docs/` give no more than read. Nothing here reaches past the
tenant: locks, limits and the GitOps repo stay with the platform team.

**One difference from GitHub:** when a service's folder has its own owners, GitHub asks only them for a review. Here the
owners of `*` keep their access to it.

- GitHub names and teams count. Email addresses are skipped, because Dex can't match them reliably.
- GitHub requires code owners to have write access, but keeps the line when someone loses it. The delivery workflow asks
  GitHub which lines are [no longer valid](https://docs.github.com/en/rest/repos/repos#list-codeowners-errors) and skips
  those.
- No file, or nobody valid in it: only the platform team sees the tenant.

The workflow reads it on each deploy and once a day, so someone who leaves loses access within a day. It only ever gives
access to that one tenant.

## Decided
- **Dex,** on each hub.
- **Access comes from the tenant's `CODEOWNERS`,** not a separate list: owners of `*` get full access, owners of a
  service's folder get it for that service, other owners read. Needed only once tenants sign in; until then there is one
  list of platform admins.
- **The traffic map has no sign-in of its own,** so a small proxy asks for the shared one, and lets in platform admins only. Who may
  see it is checked at sign-in, which lasts a day.
- **Grafana has one workspace (organisation) per tenant,** so per repository, not per service, and one for the platform team
  that searches all of them. A workspace only holds its tenant's data sources. Signing in puts people in the right ones.
- **To let another team see a tenant's data,** its owners add that team to their `CODEOWNERS`. It can then read that whole
  workspace as well as its own. Grafana can't share single dashboards between workspaces.
- **The same dashboards are installed in every workspace,** from git. An alert can also notify another team's channel.
- **Sharing a dashboard by public link is switched off:** it needs no sign-in.
- **Argo CD shows owners the state of their applications, not their pods or logs.** It hides every kind of object a tenant may
  not deploy, and that list stays short. Logs are in Grafana.
- **If GitHub is down,** the platform team uses one emergency account per tool, kept offline. Using it raises an alert.

## Done when
Two GitHub accounts from different tenants sign in, and each sees only its own applications, data and secrets. Removing
one from `CODEOWNERS` ends its access. An owner of only `/docs/` can read, but not see or change a secret.
