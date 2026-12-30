#!/usr/bin/env bash
# Grafana's alert rules, from the short form in platform/telemetry/alerts, as one ConfigMap (stdout): a rule group for every
# workspace and one more for the platform team's.
#   name, query   the alert, and a question that only answers for what is wrong, with a value above 0
#   from          the store it asks, when that isn't Mimir: audit, for the audit trail in Loki
#   panel         instead of a query: a panel of ../telemetry/dashboards/everyone/services.yaml, to start when it goes below 0
#   level         only when it is the same everywhere
#   for           how long that must last
#   says, do      what broke and for whom, and what to do next
# In production they are "act now". Anywhere else, and where that isn't known, "look today".
set -euo pipefail
dir="${1:-$(cd "$(dirname "$0")/../telemetry/alerts" && pwd)}"
echo '---'; echo 'apiVersion: v1'; echo 'kind: ConfigMap'; echo 'metadata: { name: grafana-alerts, namespace: telemetry }'; echo 'data:'
for group in everyone platform; do
  rules="$(SERVICES="$dir/../dashboards/everyone/services.yaml" yq '(.[] | select(.panel)) |= (.panel as $p | .query = (load(strenv(SERVICES)) | .panels[] | select(.title == $p) | "-(" + .query + ") > 0"))' "$dir/$group.yaml")"
  [ "$(yq '[.[] | select((.name and .query and .for and .says and .do) | not)] | length' <<<"$rules")" = 0 ] || { echo "error: $group.yaml: every alert needs name, for, query, says and do" >&2; exit 1; }
  json="$(G="$group" yq -o=json -I0 '{"title": strenv(G), "folderUid": "stonekey", "interval": 60, "rules": [to_entries | .[] | .key as $i | .value | {
    "uid": ("stonekey-" + strenv(G) + "-" + ($i | tostring)), "title": .name, "ruleGroup": strenv(G), "folderUID": "stonekey", "condition": "B", "for": .for, "noDataState": "OK", "execErrState": "Error",
    "labels": {"level": (.level // "{{ if eq $labels.deployment_environment_name \"production\" }}act now{{ else }}look today{{ end }}")},
    "annotations": {"summary": .says, "description": .do},
    "data": [
      {"refId": "A", "datasourceUid": (.from // "mimir"), "relativeTimeRange": {"from": 600, "to": 0}, "model": {"refId": "A", "expr": .query, "instant": true, "queryType": "instant"}},
      {"refId": "B", "datasourceUid": "__expr__", "relativeTimeRange": {"from": 0, "to": 0}, "model": {"refId": "B", "type": "threshold", "expression": "A", "conditions": [{"evaluator": {"type": "gt", "params": [0]}}]}}]}]}' <<<"$rules")"
  printf '  %s.json: |\n    %s\n' "$group" "$json"
done
