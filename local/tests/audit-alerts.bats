#!/usr/bin/env bats
# What in the audit trail starts an alert, and what doesn't: the shipped questions (platform/telemetry/alerts), asked of the shipped
# Loki about made-up calls to Kubernetes.

setup() {
  INFRA="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"; RUNTIME="${KIND_EXPERIMENTAL_PROVIDER:-docker}"; n="sk-audit-alerts-$$"; T="$BATS_TEST_TMPDIR"
  L="$INFRA/platform/telemetry/loki.yaml"
  yq 'select(.kind == "ConfigMap") | .data."loki.yaml"' "$L" >"$T/loki.yaml"; chmod 644 "$T/loki.yaml"
  "$RUNTIME" create --name "$n" -p 127.0.0.1::3100 --user 10001 --tmpfs /data:uid=10001 -e retention=24h \
    "$(yq 'select(.kind == "Deployment") | .spec.template.spec.containers[0].image' "$L")" -config.file=/loki.yaml -config.expand-env=true >/dev/null
  "$RUNTIME" cp "$T/loki.yaml" "$n:/loki.yaml"; "$RUNTIME" start "$n" >/dev/null
  at="http://$("$RUNTIME" port "$n" 3100 | head -1)"
  for _ in $(seq 60); do ! curl -sf "$at/ready" >/dev/null || return 0; sleep 1; done; "$RUNTIME" logs "$n" 2>&1 | tail -5; return 1
}
teardown() { "$RUNTIME" rm -f "$n" >/dev/null 2>&1 || true; }

# One call on a line: <who> <verb> <group>/<kind>[/<part of it>] <answer> [dry]. Sent as the collector does.
store() {
  python3 -c '
import json, sys, time
now = time.time_ns()
def call(who, verb, what, code, dry=""):
    group, kind, *part = what.split("/")
    said = {"message": "ValidatingAdmissionPolicy x denied request"} if code == "422" else {}
    return {"timeUnixNano": str(now), "body": {"stringValue": json.dumps({"requestURI": "/x?" + ("dryRun=All" if dry else ""), "verb": verb, "user": {"username": who},
      "objectRef": {"resource": kind, "apiGroup": group, **({"subresource": part[0]} if part else {})}, "responseStatus": {**said, "code": int(code)}}, separators=(",", ":"))}}
resource = {"attributes": [{"key": k, "value": {"stringValue": v}} for k, v in {"service.name": "kubernetes", "k8s.cluster.name": "c1"}.items()]}
print(json.dumps({"resourceLogs": [{"resource": resource, "scopeLogs": [{"logRecords": [call(*l.split()) for l in sys.stdin if l.strip()]}]}]}))' >"$T/sent.json"
  curl -sf -H 'X-Scope-OrgID: audit' -H 'Content-Type: application/json' --data-binary "@$T/sent.json" "$at/otlp/v1/logs" >/dev/null
}
# "<cluster> <who> <kind>" for each that would start.
starts() { # <alert>
  curl -sfG -H 'X-Scope-OrgID: audit' "$at/loki/api/v1/query" --data-urlencode "query=$(N="$1" yq '.[] | select(.name == strenv(N)) | .query' "$INFRA/platform/telemetry/alerts/platform.yaml")" |
    yq -p json '.data.result[].metric | [.k8s_cluster_name, .user, .kind // ""] | join(" ")' | sed 's/ $//' | sort
}
is() { for _ in $(seq 20); do [ "$(starts "$1")" != "$2" ] || return 0; sleep 1; done; diff <(echo "$2") <(starts "$1"); }

@test "audit alerts: a refused program of ours and a change outside git, and nothing that is as it should be" {
  sa=system:serviceaccount
  store <<S
$sa:crossplane-system:crossplane get /secrets 403
$sa:dex:dex create rbac.authorization.k8s.io/roles 403
$sa:openbao:openbao create admissionregistration.k8s.io/validatingadmissionpolicies 422
$sa:acme--shop:api get /secrets 403
$sa:telemetry:grafana get /secrets 200
someone get /secrets 403
someone delete admissionregistration.k8s.io/validatingadmissionpolicybindings 200
someone create rbac.authorization.k8s.io/clusterroles 201 dry
someone create apps/deployments 201
someone patch argoproj.io/applications 200
someone patch argoproj.io/appprojects 200
$sa:telemetry:grafana patch kyverno.io/clusterpolicies 200
$sa:telemetry:grafana patch networking.k8s.io/ingresses/status 200
$sa:capi-operator-system:capi-operator-manager patch rbac.authorization.k8s.io/clusterroles 200
$sa:cert-manager:cert-manager-cainjector patch admissionregistration.k8s.io/validatingwebhookconfigurations 200
S
  is "One of the platform's programs was refused something" "c1 $sa:crossplane-system:crossplane
c1 $sa:dex:dex
c1 $sa:openbao:openbao"
  is "Policies or rights were changed outside git" "c1 someone appprojects
c1 someone validatingadmissionpolicybindings
c1 $sa:telemetry:grafana clusterpolicies"
}
