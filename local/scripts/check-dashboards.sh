#!/usr/bin/env bash
# Asks the local hub every question in Grafana's dashboards, and fails for one that has no answer: a panel that would say
# "No data", unless vendor/lock.yaml says why. New clusters need a few minutes, and a service that has had requests, first.
#   check-dashboards.sh [tenant]   whose data to ask for the dashboards everyone gets
set -euo pipefail
infra="$(cd "$(dirname "$0")/../.." && pwd)"; tenant="${1:-example-org--example-service}"
# A line per panel: dashboard, title, whose data, metric that must be there if the answer is empty, store, question
questions() {
  local f who
  for f in "$infra"/platform/telemetry/dashboards/{everyone,platform}/*.yaml; do
    who=platform; [ "$(basename "$(dirname "$f")")" != everyone ] || who="$tenant"
    WHO="$who" yq '.title as $d | .panels[] | [$d, .title, strenv(WHO), .quiet // "-", .logs // "-", .query // "-"] | join("\t")' "$f"
  done
  # The vendors' have settings to pick from on screen. Asked here as they open: everything.
  for f in "$infra"/platform/telemetry/dashboards/vendor/*.json; do
    F="$(basename "$f" .json) (official)" yq -p json -oy '.. | select(tag == "!!map" and has("targets") and has("title")) | (.title | sub("^\s*$", "untitled")) as $t | .targets[] | select(.expr) | [strenv(F), $t, "platform", "-", "-", (.expr | sub("\\s+", " "))] | join("\t")' "$f" |
      sed -E 's/\$__range/3h/g; s/\$(__rate_)?interval/5m/g; s/\$grouping/namespace/g; s/\$[a-z_]+/.*/g'
  done
}
# In the hub, over one connection. Two lines for each: the answer, and whether that metric is there.
# shellcheck disable=SC2016
ask='t="$(printf "\t")"; q() { curl -s -m 20 -G -H "X-Scope-OrgID: $who" --data-urlencode "query=$2" "$1" | tr -d "\n"; echo; }
  while IFS="$t" read -r d title who quiet logs query; do
    if [ "$logs" = - ]; then q http://mimir:8080/prometheus/api/v1/query "$query"; else q http://loki:3100/loki/api/v1/query_range "$logs"; fi
    if [ "$quiet" = - ]; then echo; else q http://mimir:8080/prometheus/api/v1/query "$quiet"; fi
  done'
found() { case "$1" in *'"status":"success"'*'"result":[]'*) return 1 ;; *'"status":"success"'*) ;; *) return 1 ;; esac; }
all="$(questions | grep .)"   # yq prints an empty line for a panel that asks nothing
answers="$(kubectl --context "${HUBCTX:-kind-local-mgmt-1}" -n telemetry exec -i deploy/grafana -c workspaces -- sh -c "$ask" <<<"$all"; echo end)"
while IFS=$'\t' read -r dashboard title who _ <&3; do
  IFS= read -r answer <&4; IFS= read -r there <&4; state=EMPTY
  if found "$answer"; then state=ok; elif [[ "$answer" == *'"status":"success"'* ]] && found "$there"; then state=quiet; fi
  printf '%s\t%s\t%s\t%s\n' "$state" "$dashboard" "$title" "$who: ${answer:0:120}"
done 3<<<"$all" 4<<<"$answers" |
  # A panel can ask several questions, and one answer is enough.
  GAPS="$(yq 'to_entries | .[] | .key as $k | .value.gaps // {} | keys | .[] | $k + " (official)\t" + .' "$infra/platform/telemetry/dashboards/vendor/lock.yaml")" awk -F'\t' '
    BEGIN { n = split(ENVIRON["GAPS"], g, "\n"); for (i = 1; i <= n; i++) known[g[i]] = 1 }
    { p = $2 FS $3; if (!(p in state)) { order[++panels] = p; state[p] = $1; why[p] = $4 } else if ($1 == "ok") state[p] = "ok" }
    END { for (i = 1; i <= panels; i++) { p = order[i]; s = state[p]; if (s == "EMPTY" && p in known) s = "gap"; count[s]++
        q = p; sub(FS, ": ", q); printf "%-6s %s%s\n", s, q, (s == "EMPTY" ? "  (" why[p] ")" : "") }
      printf "%d panels: %d with data, %d with nothing to report, %d known gaps, %d empty\n", panels, count["ok"], count["quiet"], count["gap"], count["EMPTY"]; exit count["EMPTY"] > 0 }'
