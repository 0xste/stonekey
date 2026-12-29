#!/usr/bin/env bats
# What Tetragon reports becomes one readable line under the tenant it is about, and nobody else's (platform/hub/addons/telemetry-collector.yaml).
# The shipped settings in a real collector, with events as Tetragon writes them, and a second collector as the hub.

setup() {
  INFRA="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"; RUNTIME="${KIND_EXPERIMENTAL_PROVIDER:-docker}"; n="sk-tetragon-$$"; T="$BATS_TEST_TMPDIR"
  values="$(yq 'explode(.) | .spec.template.spec.source.helm.valuesObject' "$INFRA/platform/hub/addons/telemetry-collector.yaml")"
  image="$(yq '.image | .repository + ":" + .tag' <<<"$values")"
  yq '.config | {"extensions": {"headers_setter": .extensions.headers_setter}, "receivers": {"file_log/tetragon": (.receivers["file_log/tetragon"] | del(.storage))},
    "processors": (.processors | pick(["transform/identity", "partitioning"])), "exporters": {"otlp_http": .exporters.otlp_http},
    "service": {"extensions": ["headers_setter"], "pipelines": {"logs": {"receivers": ["file_log/tetragon"], "processors": (.service.pipelines["logs/tetragon"].processors - ["memory_limiter"]), "exporters": ["otlp_http"]}}}}' <<<"$values" |
    sed -E 's#\{\{ .values.endpoint \}\}#http://hub:4318#; s#\{\{[^}]*\}\}#here#g' >"$T/node.yaml"
  cat >"$T/hub.yaml" <<'Y'
receivers: { otlp: { protocols: { http: { endpoint: "0.0.0.0:4318", include_metadata: true } } } }
processors: { attributes: { actions: [{ key: stored_under, from_context: metadata.x-scope-orgid, action: upsert }] } }
exporters: { debug: { verbosity: detailed } }
service: { pipelines: { logs: { receivers: [otlp], processors: [attributes], exporters: [debug] } } }
Y
  mkdir -p "$T/var/log/tetragon"; chmod 644 "$T"/*.yaml
  "$RUNTIME" network create "$n" >/dev/null
}
teardown() { "$RUNTIME" rm -f "$n" "$n-hub" >/dev/null 2>&1 || true; "$RUNTIME" network rm "$n" >/dev/null 2>&1 || true; }
got() { "$RUNTIME" logs "$n-hub" 2>&1 | awk '/service.name: Str\(/ { s = $0; sub(/.*Str\(/, "", s); sub(/\)$/, "", s) }
  /Body: Str\(/ { b = $0; sub(/.*Body: Str\(/, "", b); sub(/\)$/, "", b) } /stored_under: / { t = $0; sub(/.*Str\(/, "", t); sub(/\)$/, "", t); print t, s ": " b }' | sort; }

@test "tetragon: each event is one line under its tenant, and a program outside any pod is nobody's" {
  pod() { echo "\"pod\":{\"namespace\":\"$1\",\"name\":\"$2-1\",\"workload\":\"$2\"}"; }
  { echo "{\"process_exec\":{\"process\":{\"binary\":\"/bin/sh\",\"arguments\":\"-c id\",$(pod org--one api)}},\"time\":\"2026-12-29T10:00:00.123456789Z\"}"
    echo "{\"process_exec\":{\"process\":{\"binary\":\"/tmp/x\",$(pod org--one api)}},\"time\":\"2026-12-29T10:00:00Z\"}"
    echo "{\"process_kprobe\":{\"process\":{\"binary\":\"/bin/cat\",\"arguments\":\"/etc/shadow\",$(pod org--two web)},\"message\":\"Read it\",\"args\":[{\"file_arg\":{\"path\":\"/etc/shadow\"}}]},\"time\":\"2026-12-29T10:00:01Z\"}"
    echo "{\"process_kprobe\":{\"process\":{\"binary\":\"/bin/wget\",$(pod org--two web)},\"message\":\"Connected\",\"args\":[{\"sock_arg\":{\"daddr\":\"169.254.169.254\"}}]},\"time\":\"2026-12-29T10:00:02Z\"}"
    echo '{"process_exec":{"process":{"binary":"/usr/bin/node-tool"}},"time":"2026-12-29T10:00:03Z"}'; } >"$T/var/log/tetragon/tetragon.log"
  "$RUNTIME" create --name "$n-hub" --network "$n" --network-alias hub "$image" --config=/hub.yaml >/dev/null
  "$RUNTIME" cp "$T/hub.yaml" "$n-hub:/hub.yaml"; "$RUNTIME" start "$n-hub" >/dev/null
  "$RUNTIME" create --name "$n" --network "$n" -u 0 "$image" --config=/node.yaml >/dev/null
  "$RUNTIME" cp "$T/node.yaml" "$n:/node.yaml"; "$RUNTIME" cp "$T/var" "$n:/var"; "$RUNTIME" start "$n" >/dev/null
  for _ in $(seq 30); do [ "$(got | wc -l)" -lt 4 ] || break; sleep 1; done; sleep 2
  diff <(printf '%s\n' "org--one api: A container started a shell or package manager: /bin/sh -c id" "org--one api: A container started a program from a folder that can be written to: /tmp/x" \
    "org--two web: Connected: /bin/wget  169.254.169.254" "org--two web: Read it: /bin/cat /etc/shadow /etc/shadow" | sort) <(got) || { "$RUNTIME" logs "$n" 2>&1 | tail -5; false; }
}
