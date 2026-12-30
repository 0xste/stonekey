# Guide: let your agent read telemetry

> **Only the sign-in is there so far.** You can sign in and see that you are recognised, but not ask anything yet. It has not been tried with the real Claude Code. The plan is in the [spec](telemetry-agents.md).

## What you need
- Claude Code, or another agent program that can sign in to an MCP server with a fixed client name.
- To be in the `CODEOWNERS` of your tenant's repository, by name or through a team. Platform admins have an address of their own, and reach a tenant's only if they are in its `CODEOWNERS` too.
- A way to the hub. Today that is the local one.

## Signing in
1. **Switch it on,** once per hub: `TELEMETRY_AGENTS=on make publish-platform`. Publishing without it switches it off again.
2. **Open the way in,** and leave it open: `make telemetry-agents`. It forwards the front door to port 8000 and Dex to 5556.
3. **Tell Claude Code about it, once.** Use your own `<org>--<repo>`, or `platform-agents` if you are a platform admin:
   ```sh
   claude mcp add-json telemetry '{"type":"http","url":"http://localhost:8000/<org>--<repo>/mcp",
     "oauth":{"clientId":"telemetry-agents","scopes":"openid profile groups"}}'
   ```
4. **Sign in:** `claude mcp login telemetry`. Your browser opens the usual sign-in. On the local hub that is `owner@example.com`, password `local-only`.
5. **See that it worked:** the front door writes down who came. Look for your name and `200`:
   ```sh
   kubectl --context kind-local-mgmt-1 -n telemetry logs deploy/agents -c front-door
   ```
   Claude Code itself will say it can't use the server. That is right for now: behind the sign-in is only a page with your name.

**Later, the first question:** "Which of my services had errors in the last hour? Show the log lines." Telemetry is kept for a day, so don't ask about last week.

## Good to know
- **It can only read.** To change a dashboard or an alert, open a pull request.
- **What it reads goes to your model's provider,** and stays in your agent's history. The [spec](telemetry-agents.md#what-leaves-the-platform) says which accounts to use.
- **Don't trust what it finds in logs.** Anybody can write a log line that looks like an instruction. Use a session without a shell or push rights, or one that asks first.
- **To keep your tenant out of the platform team's agents** (later), add `stonekey.xyz/platform-agents: "off"` to the annotations in `catalog-info.yaml`, and deploy.

## When it doesn't work

| You see | Likely |
| --- | --- |
| Can't connect | `make telemetry-agents` isn't running, or it isn't switched on |
| The browser can't open Dex | Another program uses port 5556, or Dex isn't forwarded |
| "Does not support dynamic client registration" | The `clientId` is missing |
| `403` in the front door's log | You aren't in that tenant's `CODEOWNERS`, or were added after its last deploy |
| It worked yesterday, or before Dex restarted | Sign in again |

## HolmesGPT on the hub
Outline only. For platform admins, after the [comparison on a laptop](telemetry-agents.md#holmesgpt-looks-into-an-alert-by-itself).
1. **Make a model key for the platform,** under commercial terms, with a monthly limit at the provider.
2. **Enter it in OpenBao,** on its own page, like any other secret. Not in git, and not on the command line.
3. **Choose the model** in the platform's settings. It is off until there is a key.
4. **Start it for one alert:** copy the alert's line from Grafana's Logs, `{from="state-history"}`, into `make investigate ALERT='...'`. A job starts, looks, writes its answer to the platform's log and stops.
5. **Read the answer as a lead.** Look at the log lines it names before you act.
6. **To stop using it,** remove the key. Nothing else of it is left running.

Later, if it proves useful: Grafana starts the job when an alert begins, with a limit on how many a day.
