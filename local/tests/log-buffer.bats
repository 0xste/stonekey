#!/usr/bin/env bats
# Logs outlast the hub being away (platform/hub/addons/telemetry-collector.yaml). Two real collectors in containers: the
# node's, with the shipped queue, tenant split and sign-in header, and one as the hub, which prints what it gets.
# Lines come from one file per tenant, in place of the containers' logs and the pod lookup.

setup() {
  INFRA="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"; RUNTIME="${KIND_EXPERIMENTAL_PROVIDER:-docker}"; n="sk-logs-$$-$BATS_TEST_NUMBER"; T="$BATS_TEST_TMPDIR"
  values="$(yq 'explode(.) | .spec.template.spec.source.helm.valuesObject' "$INFRA/platform/hub/addons/telemetry-collector.yaml")"
  image="$(yq '.image | .repository + ":" + .tag' <<<"$values")"
  yq '.config | {"extensions": (.extensions + {"file_storage": {"directory": "/data"}}),
    "receivers": {"file_log": {"include": ["/logs/*.log"], "start_at": "beginning", "storage": "file_storage", "resource": {}, "operators": [{"type": "move", "from": "attributes[\"log.file.name\"]", "to": "resource[\"tenant.id\"]"}]}},
    "processors": {"partitioning": .processors.partitioning}, "exporters": {"otlp_http/logs": .exporters["otlp_http/logs"]},
    "service": {"extensions": ["file_storage", "headers_setter"], "pipelines": {"logs": {"receivers": ["file_log"], "processors": ["partitioning"], "exporters": ["otlp_http/logs"]}}}}' <<<"$values" |
    sed 's#{{ .values.endpoint }}#http://hub:4318#' >"$T/node.yaml"
  cat >"$T/hub.yaml" <<'Y'
receivers: { otlp: { protocols: { http: { endpoint: "0.0.0.0:4318", include_metadata: true } } } }
processors: { attributes: { actions: [{ key: stored_under, from_context: metadata.x-scope-orgid, action: upsert }] } }
exporters: { debug: { verbosity: detailed } }
service: { pipelines: { logs: { receivers: [otlp], processors: [attributes], exporters: [debug] } } }
Y
  mkdir "$T/logs" "$T/data"; chmod 777 "$T/logs" "$T/data"; chmod 644 "$T"/*.yaml
  "$RUNTIME" network create "$n" >/dev/null
}
teardown() { "$RUNTIME" rm -f "$n" "$n-hub" >/dev/null 2>&1 || true; "$RUNTIME" network rm "$n" >/dev/null 2>&1 || true; }

node() {
  "$RUNTIME" create --name "$n" --network "$n" -u 0 "$image" --config=/node.yaml >/dev/null
  "$RUNTIME" cp "$T/node.yaml" "$n:/node.yaml"; "$RUNTIME" cp "$T/logs" "$n:/logs"; "$RUNTIME" cp "$T/data" "$n:/data"; "$RUNTIME" start "$n" >/dev/null
}
hub() { "$RUNTIME" create --name "$n-hub" --network "$n" --network-alias hub "$image" --config=/hub.yaml >/dev/null
  "$RUNTIME" cp "$T/hub.yaml" "$n-hub:/hub.yaml"; "$RUNTIME" start "$n-hub" >/dev/null; }
write() { local t; for t in org--one org--two; do seq -f "$t $1 %g" 5 >"$T/logs/$t.log.new"; cat "$T/logs/$t.log.new" >>"$T/logs/$t.log"; rm "$T/logs/$t.log.new"; "$RUNTIME" cp "$T/logs/$t.log" "$n:/logs/$t.log"; done; }
# Every line the hub got, with the tenant it was stored under.
got() { "$RUNTIME" logs "$n-hub" 2>&1 | awk '/Body: Str\(/ { b = $0; sub(/.*Str\(/, "", b); sub(/\)$/, "", b) } /stored_under: / { t = $0; sub(/.*Str\(/, "", t); sub(/\)$/, "", t); print t ": " b }' | sort; }
want() { local t w; for t in org--one org--two; do for w in "$@"; do seq -f "$t.log: $t $w %g" 5; done; done | sort; }
queued() { "$RUNTIME" logs "$n" 2>&1 | grep -c 'Exporting failed. Will retry'; }

@test "telemetry: logs written while the hub is away arrive later, once and under their own tenant, even after a crash" {
  node; write first
  for _ in $(seq 30); do [ "$(queued)" -lt 2 ] || break; sleep 1; done; [ "$(queued)" -ge 2 ]   # both tenants' batches are waiting
  "$RUNTIME" kill "$n" >/dev/null; write second; "$RUNTIME" start "$n" >/dev/null
  hub; for _ in $(seq 45); do [ "$(got | wc -l)" -lt 20 ] || break; sleep 1; done; sleep 2
  diff <(want first second) <(got) || { "$RUNTIME" logs "$n" 2>&1 | tail -5; false; }
}

@test "telemetry: the logs waiting on a node's disk stop growing at the limit" {
  # The shipped limit is a size. Here it is 200 kB, and ten times that is written.
  [ "$(yq '.exporters["otlp_http/logs"].sending_queue | .sizer + " " + .queue_size' "$T/node.yaml")" = "bytes 268435456" ]
  yq -i '.exporters["otlp_http/logs"].sending_queue |= (.queue_size = 200000 | .batch.min_size = 10000 | .batch.max_size = 50000)' "$T/node.yaml"
  node; for i in 1 2 3 4; do awk -v i="$i" 'BEGIN { for (n = 0; n < 5000; n++) printf "%s %d %090d\n", "line", i, n }' >"$T/logs/org--$i.log"; "$RUNTIME" cp "$T/logs/org--$i.log" "$n:/logs/org--$i.log"; done
  for _ in $(seq 30); do ! "$RUNTIME" logs "$n" 2>&1 | grep -q "queue is full" || break; sleep 1; done
  "$RUNTIME" logs "$n" 2>&1 | grep -q "queue is full"; sleep 3
  "$RUNTIME" cp "$n:/data" "$T/kept"; kept="$(du -sk "$T/kept" | cut -f1)"; echo "kept $kept kB"; [ "$kept" -lt 1000 ]
  [ "$("$RUNTIME" inspect "$n" --format '{{.State.Running}}')" = true ]
}
