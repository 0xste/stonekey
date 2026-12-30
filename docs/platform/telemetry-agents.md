# Spec: agents that read telemetry

Status: **agreed.** Step 1, the sign-in, is written but not yet tried with Claude Code. The rest isn't built. It was looked up on 30 December 2026, in the projects' own docs and source. [Setup guide](telemetry-agents-setup.md).

## Goal
An engineer's AI agent can look at metrics, logs, traces, alerts and dashboards, sees no more than it should, and can't change anything.

## Today
Only people can look, in Grafana, after [signing in](sign-in.md). Each tenant has a workspace that can only ask for its own data. An agent has no way in.

## Proposal
**One read-only [Grafana MCP server](https://github.com/grafana/mcp-grafana) on the hub, behind our sign-in, with an address for each tenant.** Nobody handles a Grafana token.
It is from Grafana Labs, Apache 2.0, not a CNCF project, and at [2.10.0](https://github.com/grafana/mcp-grafana/releases/tag/v2.10.0) of 18 December 2026.

```
agent --signs in as its person--> Dex
agent --Dex's token--> front door --the workspace's Grafana token--> MCP server --> Grafana
```
1. The agent opens `http://localhost:8000/<org>--<repo>/mcp`, through a port-forward now and the private network later. It is told to sign in, and the browser opens Dex.
2. **The front door** is nginx. It asks oauth2-proxy whether the token is real, meant for this, and whose. Then it checks that person, or one of their teams, against the tenant's
   `CODEOWNERS`, the list Grafana uses too.
3. If they belong, it adds that workspace's Grafana token, a Viewer's. If not, they are refused. So is anyone who sends a Grafana
   or identity header of their own. The server also [refuses requests without a token](https://github.com/grafana/mcp-grafana/blob/v2.10.0/docs/sources/configure/command-line-flags.md#run-in-per-user-mode).

All three share a pod, and only the front door can be reached. It isn't Grafana's pod: there, a part that breaks would make Grafana unready too, and each change would restart it. The price is that the
workspaces' tokens have to get from one pod to the other. Step 2 settles how.

### Does the sign-in work?
**Mostly, on paper.** The [MCP standard](https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization) uses ordinary OAuth. For Dex 2.46.1 and Claude Code:

| Needed | |
| --- | --- |
| The agent is known to Dex | Dex can't register new ones by itself ([proposed](https://github.com/dexidp/dex/pull/4988)). The standard allows a fixed name, and Claude Code [takes one](https://code.claude.com/docs/en/mcp#use-pre-configured-oauth-credentials): `--client-id telemetry-agents`. An agent program without that setting can't sign in |
| The way back to the agent | Works: for a client without a secret, Dex [accepts any port on localhost](https://github.com/dexidp/dex/blob/v2.46.1/server/authflow/request.go). It all happens on the engineer's machine, so nothing has to be on the internet |
| The token says who it is | Works: Dex's access token [holds the name and teams](https://github.com/dexidp/dex/blob/v2.46.1/server/tokens/issuer.go) |
| The token is for this server only | Nearly: Dex ignores which server was asked for, and names the client instead. So it is refused by our other tools, but the same for all tenants. The front door's check keeps those apart |
| The server says where to sign in | **Missing** in the MCP server and in oauth2-proxy. It is one small fixed answer, which nginx gives |
| HTTPS for Dex | **Missing on a laptop.** [The standard demands it](https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization/security-considerations). Whether Claude Code insists is not in its docs, nor whether it finds `dex.localhost`, which browsers do by themselves |

**If the last row fails,** the server side stays the same. A small script signs the person in at Dex with a code, and Claude Code
[asks it for the token](https://code.claude.com/docs/en/mcp#use-dynamic-headers-for-custom-authentication). Either way nobody needs a Grafana token.

### Why this one

| | New parts | Who holds a Grafana token | |
| --- | --- | --- | --- |
| **One server for all, on the hub** | The MCP server. nginx and oauth2-proxy [we use already](../../platform/workload/traffic-map/proxy.yaml), elsewhere | Nobody | **Chosen.** One of each, however many tenants. A mistake in the front door could mix tenants, so that is what we test most |
| A server for each tenant, on the hub | The same, times the tenants | Nobody | Further apart, but each costs memory, and the front door stays: oauth2-proxy alone can check names or teams, not both |
| Envoy Gateway as the front door | Its controller and a proxy: the hub doesn't run it | Nobody | More to run for the same check |
| Grafana checks Dex's token itself | None | Nobody | It reads [who belongs where](https://github.com/grafana/grafana/blob/v13.4.1/pkg/services/authn/clients/jwt.go) only when it starts, so each new tenant needs a restart, and [wants HTTPS](https://github.com/grafana/grafana/blob/v13.4.1/pkg/services/auth/jwt/key_sets.go) |
| On the engineer's machine | A program on each machine | Each engineer, for a day | Simplest, but tokens get copied, and leaving a team doesn't end them |

**Memory:** the MCP server's docs give no number, so we measure it. nginx and oauth2-proxy ask for 16 MiB each today. The hub uses about 5.5 GB of a 12 GB laptop.

### Read-only, twice
1. **Grafana:** the token is a Viewer's, [for one workspace](https://grafana.com/docs/grafana/latest/administration/service-accounts/).
2. **The server:** a [settings file](https://github.com/grafana/mcp-grafana/blob/v2.10.0/docs/sources/configure/enable-and-disable-tools.md) with `mode: read-only` and only these kinds of tools: `search`,
   `datasource`, `prometheus`, `loki`, `tempo`, `alerting`, `dashboard`, `navigation`. Not `api`, which is on by default and calls Grafana directly.

Its [reports to Grafana Labs](https://github.com/grafana/mcp-grafana/blob/v2.10.0/docs/sources/anonymous-usage-statistics.md) are off. The front door logs who asked, for which tenant and when.

### What leaves the platform
**Everything the agent reads goes to the company behind its model,** and stays on the engineer's disk. Claude Code keeps it
[30 days by default in both places](https://code.claude.com/docs/en/data-usage), and commercial terms rule out training on it unless you opt in. Personal accounts may allow training, so they are out.
- **We will hide secrets in the collector,** before they are stored. Today that is done only for commands in the audit trail. It catches the usual forms, never all.
- **Personal data can't be recognised reliably.**

### An agent believes what it reads
Anyone who can cause a log line, even with a web request, can write to the agent, and [no sure way to prevent that is known](https://genai.owasp.org/llmrisk/llm01-prompt-injection/). What limits the damage:
- It can't change anything through Grafana, and a tenant's agent has no other tenant's data to give away.
- The danger is its other tools: a shell, git, a cluster, the web. Use a session without them, or one that asks first. We can't enforce that.
- The platform's agent reads all tenants, so it is the most exposed. For one tenant, use that tenant's address if you are in its `CODEOWNERS`.

## The paved path
An agent that adds a [capability](capabilities.md) uses it to find out why its check failed, whether its dashboard has data and whether its alert starts, for the two test tenants only.
**The proof stays with the check,** which asks the stores itself and keeps the answer. "The agent saw it work" counts for nothing.

## HolmesGPT: looks into an alert by itself
[HolmesGPT](https://github.com/HolmesGPT/holmesgpt) is Apache 2.0, in the [CNCF sandbox](https://www.cncf.io/projects/holmesgpt/), and at 0.50.0 of 19 December 2026. **It can run on the hub, as a job for one alert that then
stops,** not as a service:
- **No API to close.** A [critical hole](https://github.com/HolmesGPT/holmesgpt/security/advisories/GHSA-6m4w-cmhp-f95f) in 2026, fixed in 0.34.0, was in its API together with its shell.
- **Its shell, Kubernetes and internet tools off.** The shell is [on by default](https://github.com/HolmesGPT/holmesgpt/blob/0.50.0/docs/data-sources/builtin-toolsets/bash.md). No Kubernetes account. It can reach only Grafana and the model.
- **A Grafana token for that run,** for `platform-agents`, valid for an hour, and an MCP server of its own in the same pod.
- **The platform's own model key,** kept in OpenBao, with a spending limit at the provider. Never a person's.
- **Cost:** in [its own tests](https://github.com/HolmesGPT/holmesgpt/blob/0.50.0/docs/development/evaluations/history/results_20261104_150441.md) $0.04 to $0.20 a question on average, by model, and up to $0.45. Its chart asks for 2 GiB of memory, which a laptop hub has only just.

**A laptop comparison should still come first:** cause each of the nine [alerts](alerts.md), and give the same text to HolmesGPT and to the engineer's own agent. If that agent does as well, there is nothing to
build, no key to keep and no memory to find.

## Decided
- **On the hub, behind sign-in with Dex,** and a [guide](telemetry-agents-setup.md) for people, if the first step below works.
- **Short-lived sign-in,** a day, as with our other tools. Dex asks GitHub for the person's teams again when it is renewed. Someone listed by name loses access at the tenant's next deploy, as in Grafana.
- **The platform team's agents get an address of their own,** `platform-agents`: a workspace with all tenants' data, for platform admins.
- **A tenant's data is in it by default, and a tenant can opt out:** `stonekey.xyz/platform-agents: "off"` in its `catalog-info.yaml`, so whoever may approve that file decides. The platform team still sees the
  data in Grafana. The tenant's own agents aren't affected.
- **The audit trail is off limits to agents** unless whoever runs the platform switches it on: one line in `platform/inventory/telemetry.yaml`, only for `platform-agents`. It holds names,
  email addresses and commands.
- **Only models under contract** may see telemetry, with terms that rule out training on it. Until later it is a rule for people, as we can't check it. Quite a bit later, agents reach their models only through one
  central service of ours, such as [LiteLLM](https://github.com/BerriAI/litellm), which can enforce it. It isn't looked into yet, and gets its own spec.
- **HolmesGPT is tried, and meant for the hub.**
- **Our own Grafana stays the default,** for laptops and everything before production. Grafana Cloud is an option for production, not decided. It has
  [an MCP server of its own](https://grafana.com/docs/grafana-cloud/ai-tools/mcp-servers/cloud-mcp/), where people sign in with their browser and the agent gets no more than they have. So the front door, the MCP server
  and the tokens wouldn't be needed there. It is part of Grafana Assistant, each person counts as an active user of it, and
  [read-only is a choice](https://grafana.com/docs/grafana-cloud/ai-tools/mcp-servers/cloud-mcp/register-oauth-client/#choose-allowed-access). Not looked into: how tenants are kept apart there.

## In steps
1. **Only the sign-in,** on the local hub: a client in Dex, and nginx with oauth2-proxy in front of a page that says who you are. Then sign in with the real Claude Code. This settles what is unknown.
   **Written,** off unless published with `TELEMETRY_AGENTS=on`.
2. The MCP server behind it, `platform-agents` and the opt-out. Measure the memory.
3. Hiding secrets in the collector. Before any real tenant.
4. HolmesGPT: the comparison, then the job on the hub.

## Tests
- **Without a cluster,** in `local/tests/telemetry-agents.bats`, with the real Dex, Grafana and front door: an owner reads their tenant's logs, by name and by team. For another tenant's address they are refused, also when
  they send a Grafana token or workspace number of their own. So are a stranger, no token, an expired one, and one meant for Argo CD.
- **Read-only:** the Viewer's token can't save a dashboard, and the server's list of tools is exactly the one we expect.
- **On the local clusters:** a marked log line of tenant A is found at A's address and in `platform-agents`, not at B's. After A opts out, not in `platform-agents` either.

## Question
1. **HolmesGPT on a laptop once, before the hub?** Suggested: yes, for the reasons above. If you'd rather start on the hub, the job is the same as described. It holds nothing up.

## Done when
An engineer goes from nothing to a first answer with only the guide, their agent finds the cause of a broken example service, and the tests above pass.
