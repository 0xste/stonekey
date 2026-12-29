#!/usr/bin/env bash
# Grafana's dashboards, from the short form in platform/telemetry/dashboards, as one ConfigMap (stdout). Those in everyone/
# go to every workspace, those in platform/ only to the platform team's. So do the vendors' own in vendor/, as they are but for
# the title and tags (vendor/lock.yaml says where each is from).
#   title:   the dashboard's name
#   from:    whose it is, and why it isn't a vendor's
#   panels:  title, and query (metrics) or logs (a log search). Optional: legend, unit (Grafana's name for it),
#            type (timeseries, or stat for only the latest value. A log search that counts needs it too), quiet (an empty panel is good news, as long as this
#            metric has data; for local/scripts/check-dashboards.sh)
# Two panels a row, in this order. All are tagged managed-in-git: changes made on screen are lost.
set -euo pipefail
dir="${1:-$(cd "$(dirname "$0")/../telemetry/dashboards" && pwd)}"
echo '---'; echo 'apiVersion: v1'; echo 'kind: ConfigMap'; echo 'metadata: { name: grafana-dashboards, namespace: telemetry }'; echo 'data:'
for f in "$dir"/{everyone,platform}/*.yaml; do
  name="$(basename "$f" .yaml)"
  json="$(NAME="stonekey-$name" yq -o=json -I0 '(.panels[] | select(has("logs"))) |= {"type": "logs", "from": "loki", "query": .logs} + . |
    .panels[] |= {"type": "timeseries", "from": "mimir", "unit": "short", "legend": ""} + . |
    {"uid": strenv(NAME), "title": .title, "tags": ["managed-in-git", "stonekey"], "schemaVersion": 41, "refresh": "1m", "time": {"from": "now-3h", "to": "now"},
    "panels": [.panels | to_entries | .[] | .key as $i | .value | {
      "id": ($i + 1), "title": .title, "type": .type,
      "gridPos": {"x": (($i % 2) * 12), "y": (($i - ($i % 2)) * 4), "w": 12, "h": 8},
      "datasource": {"uid": .from},
      "fieldConfig": {"defaults": {"unit": .unit, "min": 0}, "overrides": []},
      "targets": [{"refId": "A", "expr": .query, "legendFormat": .legend, "instant": (.type == "stat"), "range": (.type != "stat")}]}]}' "$f")"
  [ "$(yq '[.panels[] | select((.targets[0].expr // "") == "" or (.title // "") == "")] | length' <<<"$json")" = 0 ] || { echo "error: ${f##*/}: every panel needs a title, and a query or logs" >&2; exit 1; }
  printf '  %s.%s.json: |\n    %s\n' "$(basename "$(dirname "$f")")" "$name" "$json"
done
for f in "$dir"/vendor/*.json; do
  json="$(yq -p json -o json -I0 'del(.id) | .title += " (official)" | .tags = ["managed-in-git", "official"]' "$f")"
  printf '  platform.vendor-%s: |\n    %s\n' "$(basename "$f")" "$json"
done
