#!/usr/bin/env bats
# What Grafana is told about each tenant's workspace (workspaces.sh in platform/telemetry/grafana.yaml), with a stand-in for curl that
# plays the hub's control plane and Grafana. local/tests/grafana.bats does the same with the real Grafana.

setup() {
  T="$BATS_TEST_TMPDIR"; mkdir "$T/bin" "$T/admin"; M="$BATS_TEST_DIRNAME/../../telemetry/grafana.yaml"
  yq 'select(.kind == "ConfigMap") | .data."workspaces.sh"' "$M" | sed "s#/tmp/#$T/#g; s#/admin/#$T/admin/#g" >"$T/workspaces.sh"
  cat >"$T/bin/curl" <<'STUB'
#!/usr/bin/env bash
org=1 body= how=GET as=
while [ $# -gt 0 ]; do case "$1" in "X-Grafana-Org-Id: "*) org="${1##* }" ;; -d) body="$2"; shift ;; -X) how="$2"; shift ;; -u) as="$2"; shift ;; http*) url="$1" ;; esac; shift; done
[ -z "$as" ] || echo "$as" >>"$T/signed-in"
case "$how $url" in
  "GET http://kube/api/v1/namespaces/telemetry/secrets/grafana-admin") echo x >>"$T/read"; printf 'apiVersion: v1\n'; [ ! -s "$T/kept" ] || printf 'data:\n  password: %s\n' "$(cat "$T/kept")"; printf 'kind: Secret\nmetadata:\n  name: grafana-admin\n' ;;
  "PATCH http://kube/api/v1/namespaces/telemetry/secrets/grafana-admin") yq -p json -oy .data.password <<<"$body" >"$T/kept"; echo x >>"$T/patched" ;;
  *kube/api/v1/namespaces\?*) printf -- '- metadata:\n    annotations:\n      stonekey.xyz/viewers: owner\n    name: org--%s\n' one two ;;
  *kube*) exit 22 ;;
  # The rest is Grafana. It forgets everything when it restarts.
  "PUT "*/orgs/1) touch "$T/has-workspaces" ;;
  */orgs/name/platform) [ -e "$T/has-workspaces" ] || exit 22 ;;
  */orgs/name/org--one) echo '{"id":2}' ;;
  */orgs/name/org--two) echo '{"id":3}' ;;
  */api/datasources/uid/*) printf '%s' "$body" | O="$org" yq -p json -o json -I0 '. + {"workspace": strenv(O)}' >>"$T/sources" ;;
esac
STUB
  # Between rounds: Grafana restarts after the first if asked, and the script ends after the last.
  printf '#!/bin/sh\necho x >>"$T/rounds"; n=$(($(wc -l <"$T/rounds")))\n[ "$n" != 1 ] || [ -z "${RESTART:-}" ] || rm -f "$T/has-workspaces"\n[ "$n" -lt "${ROUNDS:-1}" ] || kill $PPID\n' >"$T/bin/sleep"
  chmod +x "$T"/bin/*; export T; run_it
}
run_it() {
  rm -f "$T"/{rounds,read,ready,sources,signed-in,patched,has-workspaces}
  PATH="$T/bin:$PATH" G=http://grafana KUBE=http://kube SA=/none ADMINS=admin SIGN_IN='"enabled":true' sh "$T/workspaces.sh" >"$T/log" 2>&1 || true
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

@test "workspaces: the admin password is made once, and kept for when either of the two restarts" {
  kept="$(base64 -d <"$T/kept")"; [ "${#kept}" -ge 30 ]; [ "$(sort -u "$T/signed-in")" = "admin:$kept" ]
  rm "$T/admin/password"; run_it   # a new pod of its own
  [ ! -e "$T/patched" ]; [ "$(sort -u "$T/signed-in")" = "admin:$kept" ]
  rm "$T/kept"; run_it             # the Secret is gone, but Grafana still has the old password
  [ "$(base64 -d <"$T/kept")" = "$kept" ]
}

@test "workspaces: they are made again when Grafana has restarted, and only then" {
  times() { grep -c "^workspaces: " "$T/log"; }
  ROUNDS=3 run_it; [ "$(times)" = 1 ]
  [ "$(grep -c x "$T/read")" = 1 ]   # not every round: each time is a line in the audit trail
  RESTART=1 ROUNDS=3 run_it; [ "$(times)" = 2 ]
}

@test "workspaces: Grafana's own pod can't ask the hub's control plane anything" {
  pod() { D="$1" yq -o json 'select(.kind == "Deployment" and .metadata.name == strenv(D)) | .spec.template.spec' "$M" | yq -p json -oy "$2"; }
  [ "$(pod grafana '.containers[].name')" = grafana ]; [ "$(pod grafana .automountServiceAccountToken)" = false ]
  [ "$(pod grafana '[.volumes[] | select(.projected)] | length')" = 0 ]; [ "$(pod grafana '.serviceAccountName + " " + (.automountServiceAccountToken | tostring)')" = "default false" ]
  [ "$(pod grafana-workspaces '.containers[].name')" = workspaces ]
  # In git the Secret is empty. The helper may only touch that one, and Grafana waits for its password.
  [ "$(yq -N 'select(.kind == "Secret") | .metadata.name + " " + ([has("data"), has("stringData")] | join(","))' "$M")" = "grafana-admin false,false" ]
  [ "$(yq -N 'select(.kind == "Role") | .rules[] | (.resourceNames | join(",")) + " " + (.verbs | join(","))' "$M")" = "grafana-admin get,patch" ]
  [ "$(pod grafana '.volumes[] | select(.secret) | .secret.secretName + " " + .secret.items[0].key + " " + (.secret.optional // false | tostring)')" = "grafana-admin password false" ]
}
