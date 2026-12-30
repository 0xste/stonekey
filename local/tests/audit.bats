#!/usr/bin/env bats
# Who signed in and who touched a secret is kept apart from other logs, even when the store was away (platform/telemetry/audit.yaml).
# The shipped settings in a real collector. Stand-ins: files as a node has them, and a second collector as the store.

setup() {
  INFRA="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"; RUNTIME="${KIND_EXPERIMENTAL_PROVIDER:-docker}"; n="sk-audit-$$"; T="$BATS_TEST_TMPDIR"
  file="$INFRA/platform/telemetry/audit.yaml"
  yq 'select(.kind == "ConfigMap") | .data."config.yaml"' "$file" >"$T/node.yaml"
  image="$(yq 'select(.kind == "DaemonSet") | .spec.template.spec.containers[0].image' "$file")"
  cat >"$T/hub.yaml" <<'Y'
receivers: { otlp: { protocols: { http: { endpoint: "0.0.0.0:4318", include_metadata: true } } } }
processors: { attributes: { actions: [{ key: stored_under, from_context: metadata.x-scope-orgid, action: upsert }] } }
exporters: { debug: { verbosity: detailed } }
service: { pipelines: { logs: { receivers: [otlp], processors: [attributes], exporters: [debug] } } }
Y
  mkdir "$T/data"; chmod 777 "$T/data"; chmod 644 "$T"/*.yaml
  "$RUNTIME" network create "$n" >/dev/null
}
teardown() { "$RUNTIME" rm -f "$n" "$n-hub" >/dev/null 2>&1 || true; "$RUNTIME" network rm "$n" >/dev/null 2>&1 || true; }

line() { mkdir -p "$T/var/log/pods/$1"; echo "2026-12-29T10:00:00.000000000Z stdout F $2" >>"$T/var/log/pods/$1/0.log"; }
got() { "$RUNTIME" logs "$n-hub" 2>&1 | awk '/service.name: Str\(/ { s = $0; sub(/.*Str\(/, "", s); sub(/\)$/, "", s) }
  /Body: Str\(/ { b = $0; sub(/.*Str\(/, "", b); sub(/\)$/, "", b) } /stored_under: / { t = $0; sub(/.*Str\(/, "", t); sub(/\)$/, "", t); print t, s ": " b }' | sort; }

@test "audit: sign-ins, secret changes, backups and direct changes to the hub are kept under audit, and nothing else, also from while the store was away" {
  line openbao_openbao-1_a1/openbao '{"operation":"patch"}'
  line dex_dex-1_a2/dex '{"msg":"login successful"}'
  line argocd_argocd-server-1_a3/server "not asked for"
  line openbao_openbao-backup-1_a4/snapshot "a backup's own words"
  line openbao_openbao-backup-1_a4/upload "upload: ../work/openbao.snap to s3://backups/2026-12-29T10-00-00Z.snap"
  mkdir -p "$T/var/log/kubernetes"; printf '%s\n' '{"verb":"delete"}' '{"uri":"/exec?command=put&command=DB_PASSWORD%3Dhunter2&command=x"}' '{"uri":"/exec?command=--password&command=hunter2&command=ls"}' '{"uri":"/exec?command=--password\u0026command=hunter2\u0026command=ls"}' >"$T/var/log/kubernetes/audit.log"
  [ "$(yq '.processors["transform/commands"].log_statements[0]' "$T/node.yaml")" = "$(yq 'explode(.) | .spec.template.spec.source.helm.valuesObject.config.processors["transform/commands"].log_statements[0]' "$INFRA/platform/hub/addons/telemetry-collector.yaml")" ]   # the same on both
  "$RUNTIME" create --name "$n" --network "$n" -u 0 "$image" --config=/node.yaml >/dev/null
  "$RUNTIME" cp "$T/node.yaml" "$n:/node.yaml"; "$RUNTIME" cp "$T/data" "$n:/data"; "$RUNTIME" cp "$T/var" "$n:/var"
  "$RUNTIME" start "$n" >/dev/null
  for _ in $(seq 30); do ! "$RUNTIME" logs "$n" 2>&1 | grep -q 'Exporting failed. Will retry' || break; sleep 1; done
  "$RUNTIME" kill "$n" >/dev/null; "$RUNTIME" start "$n" >/dev/null
  "$RUNTIME" create --name "$n-hub" --network "$n" --network-alias telemetry.telemetry.svc "$image" --config=/hub.yaml >/dev/null
  "$RUNTIME" cp "$T/hub.yaml" "$n-hub:/hub.yaml"; "$RUNTIME" start "$n-hub" >/dev/null
  for _ in $(seq 45); do [ "$(got | wc -l)" -lt 7 ] || break; sleep 1; done; sleep 2
  diff <(printf '%s\n' 'audit dex: {"msg":"login successful"}' 'audit kubernetes: {"uri":"/exec?command=--password&command=*****&command=ls"}' 'audit kubernetes: {"uri":"/exec?command=--password\u0026command=*****\u0026command=ls"}' 'audit kubernetes: {"uri":"/exec?command=put&command=DB_PASSWORD%3D*****&command=x"}' 'audit kubernetes: {"verb":"delete"}' 'audit openbao: {"operation":"patch"}' 'audit upload: upload: ../work/openbao.snap to s3://backups/2026-12-29T10-00-00Z.snap' | sort) <(got) || { "$RUNTIME" logs "$n" 2>&1 | tail -5; false; }
}
