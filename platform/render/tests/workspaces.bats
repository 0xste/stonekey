#!/usr/bin/env bats
# What Grafana is told about each tenant's workspace (workspaces.sh in platform/telemetry/grafana.yaml), with a stand-in for curl that
# writes down every request. local/tests/grafana.bats does the same with the real Grafana.

setup() {
  T="$BATS_TEST_TMPDIR"; mkdir "$T/bin"
  yq 'select(.kind == "ConfigMap") | .data."workspaces.sh"' "$BATS_TEST_DIRNAME/../../telemetry/grafana.yaml" | sed "s#/tmp/#$T/#g" >"$T/workspaces.sh"
  cat >"$T/bin/curl" <<'STUB'
#!/usr/bin/env bash
org=1 body=
while [ $# -gt 0 ]; do case "$1" in "X-Grafana-Org-Id: "*) org="${1##* }" ;; -d) body="$2"; shift ;; http*) url="$1" ;; esac; shift; done
case "$url" in
  */namespaces?*) printf -- '- metadata:\n    annotations:\n      stonekey.xyz/viewers: owner\n    name: org--%s\n' one two ;;
  */orgs/name/org--one) echo '{"id":2}' ;;
  */orgs/name/org--two) echo '{"id":3}' ;;
  */api/datasources/uid/*) printf '%s' "$body" | O="$org" yq -p json -o json -I0 '. + {"workspace": strenv(O)}' >>"$OUT" ;;
esac
STUB
  printf '#!/bin/sh\nkill $PPID\n' >"$T/bin/sleep"; chmod +x "$T"/bin/*   # one round is enough
  OUT="$T/sources" PATH="$T/bin:$PATH" G=http://grafana KUBE=http://kube SA=/none ADMINS=admin SIGN_IN='"enabled":true' sh "$T/workspaces.sh" >"$T/log" 2>&1 || true
  grep -q "^workspaces: platform|org--one|org--two$" "$T/log" || { cat "$T/log"; false; }
}
# <workspace> <its data source> <what to read>
of() { W="$1" U="$2" yq -p json -o yaml -N "select(.workspace == strenv(W) and .uid == strenv(U)) | $3" "$T/sources"; }

@test "workspaces: a log line links to its trace and a trace to its logs, in every workspace and only inside it" {
  whose=("" "platform|org--one|org--two" org--one org--two)
  for w in 1 2 3; do
    [ "$(of $w loki '.jsonData.derivedFields[] | .datasourceUid + " " + .url' | sort -u)" = 'tempo ${__value.raw}' ]
    [ "$(of $w tempo '.jsonData.tracesToLogsV2 | .datasourceUid + " " + .filterByTraceID + " " + (.tags[] | .key + "=" + .value)')" = "loki true service.name=service_name" ]
    # Grafana looks a link's data source up in the same workspace. There, both only ask for this tenant.
    for uid in loki tempo; do [ "$(of $w $uid '.secureJsonData.httpHeaderValue1')" = "${whose[$w]}" ]; done
  done
  # The audit trail has no traces.
  [ "$(of 1 audit '.jsonData | keys | join(" ")')" = httpHeaderName1 ]
}

@test "workspaces: a trace's ID is found the way logs usually write it, and nothing else is" {
  id=0af7651916cd43dd8448eb211c80319c
  [ "$(of 2 loki '.jsonData.derivedFields[] | select(.matcherType == "label") | .matcherRegex')" = '^trace_id$' ]   # sent as OpenTelemetry
  in_line="$(of 2 loki '.jsonData.derivedFields[] | select(.matcherType == "regex") | .matcherRegex')"
  found() { [[ "$1" =~ $in_line ]] && [ "${BASH_REMATCH[1]}" = "$id" ]; }
  for line in "{\"level\":\"error\",\"trace_id\":\"$id\"}" "{\"traceId\": \"$id\"}" "level=error traceID=$id msg=x" "[trace_id=$id span_id=00f067aa0ba902b7]" "trace_id: $id"; do found "$line" || { echo "missed: $line"; false; }; done
  for line in "commit $id" "{\"trace_id\":\"\"}" "trace_id=1234" "request_id=$id"; do ! found "$line" || { echo "wrong: $line"; false; }; done
}
