#!/usr/bin/env bats
# What starts an alert, and what doesn't: the shipped questions (platform/telemetry/alerts), asked of the shipped Mimir about
# made-up services. How long each has to last is Grafana's part, and isn't tested here.

setup() {
  INFRA="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"; RUNTIME="${KIND_EXPERIMENTAL_PROVIDER:-docker}"; n="sk-alerts-$$-$BATS_TEST_NUMBER"; T="$BATS_TEST_TMPDIR"
  M="$INFRA/platform/telemetry/mimir.yaml"
  yq 'select(.kind == "ConfigMap") | .data."mimir.yaml"' "$M" >"$T/mimir.yaml"; chmod 644 "$T/mimir.yaml"
  GITOPS_DIR="$T/gitops" NO_COMMIT=1 "$INFRA/platform/render/publish-platform.sh"
  "$RUNTIME" create --name "$n" -p 127.0.0.1::8080 --user 10001 --tmpfs /data:uid=10001 -e retention=24h \
    "$(yq 'select(.kind == "Deployment") | .spec.template.spec.containers[0].image' "$M")" -config.file=/mimir.yaml -config.expand-env=true >/dev/null
  "$RUNTIME" cp "$T/mimir.yaml" "$n:/mimir.yaml"; "$RUNTIME" start "$n" >/dev/null
  at="http://$("$RUNTIME" port "$n" 8080 | head -1)"
  for _ in $(seq 60); do ! curl -sf "$at/ready" >/dev/null || return 0; sleep 1; done; "$RUNTIME" logs "$n" 2>&1 | tail -5; return 1
}
teardown() { "$RUNTIME" rm -f "$n" >/dev/null 2>&1 || true; }

# Stores the last 40 minutes, one number a minute. A line on stdin: <metric>{<labels>} <its value at minute i, 0 to 39>
store() {
  python3 -c '
import json, re, sys, time
now = int(time.time())
def points(labels, value):
    attributes = [{"key": k, "value": {"stringValue": v}} for k, v in re.findall(r"(\w+)=\"([^\"]*)\"", labels)]
    return [{"attributes": attributes, "timeUnixNano": str((now - 60 * (39 - i)) * 10**9), "asDouble": float(eval(value, {"i": i}))} for i in range(40)]
rows = [re.match(r"(\w+)\{(.*)\} (.+)", line).groups() for line in sys.stdin if line.strip()]
print(json.dumps({"resourceMetrics": [{"scopeMetrics": [{"metrics": [{"name": m, "gauge": {"dataPoints": points(l, v)}} for m, l, v in rows]}]}]}))' >"$T/sent.json"
  curl -sf -H 'X-Scope-OrgID: test' -H 'Content-Type: application/json' --data-binary "@$T/sent.json" "$at/otlp/v1/metrics" >/dev/null
}
# "<alert>: <what it is about>" for each that would start. Not those that start when nothing is there.
starts() { # <everyone or platform> <label>...
  F="$1.json" yq 'select(.metadata.name == "grafana-alerts") | .data[strenv(F)]' "$T/gitops/platform/telemetry/grafana.yaml" |
    yq -p json -o json -I0 '.rules[] | select(.data[0].datasourceUid == "mimir") | {"title": .title, "q": .data[0].model.expr}' | python3 -c '
import json, sys, urllib.parse, urllib.request
for rule in map(json.loads, sys.stdin):
    if rule["q"].find("absent(") >= 0: continue
    ask = urllib.request.Request(sys.argv[1] + "/prometheus/api/v1/query?" + urllib.parse.urlencode({"query": rule["q"]}), headers={"X-Scope-OrgID": "test"})
    for one in json.load(urllib.request.urlopen(ask))["data"]["result"]:
        if float(one["value"][1]) > 0: print(rule["title"] + ":", " ".join(one["metric"][l] for l in sys.argv[2:] if l in one["metric"]))' "$at" "${@:2}" | sort
}
is() { for _ in $(seq 20); do [ "$(starts "${@:2}")" != "$1" ] || return 0; sleep 1; done; diff <(echo "$1") <(starts "${@:2}"); }

@test "alerts: a service that fails, is slow or used up its day, and not one with hardly any requests" {
  # <service> <good, failed and slow requests a minute>
  while read -r service good failed slow; do
    of="deployment_environment_name=\"production\",k8s_cluster_name=\"c1\",k8s_namespace_name=\"org--one\",service_name=\"$service\",envoy_cluster_name=\"httproute/org--one/$service/rule/0\""; all=$((good + failed))
    echo "envoy_cluster_upstream_rq_xx{$of,envoy_response_code_class=\"2\"} i*$good"
    [ "$failed" = 0 ] || echo "envoy_cluster_upstream_rq_xx{$of,envoy_response_code_class=\"5\"} i*$failed"
    for le in 500 1000; do echo "envoy_cluster_upstream_rq_time_bucket{$of,le=\"$le\"} i*$((all - slow))"; done
    for le in 2500 +Inf; do echo "envoy_cluster_upstream_rq_time_bucket{$of,le=\"$le\"} i*$all"; done
    echo "envoy_cluster_upstream_rq_time_count{$of} i*$all"
  done <<'S' | store
well 1000 1 10
fails 90 10 0
slips 990 10 0
slow 100 0 20
quiet 1 1 2
S
  is "A service is slow: slow
Many requests fail: fails
The allowance for a day is used up: fails 99.5% succeed
The allowance for a day is used up: slips 99.5% succeed
The allowance for a day is used up: slow 95% within a second" everyone service_name objective
}

@test "alerts: a container stopped for its memory just now, not one from before or for another reason" {
  while read -r pod reason since; do
    of="k8s_cluster_name=\"c1\",k8s_namespace_name=\"org--one\",k8s_pod_name=\"$pod\",container=\"app\""
    echo "kube_pod_container_status_restarts_total{$of} i>=$since"
    echo "kube_pod_container_status_last_terminated_reason{$of,reason=\"$reason\"} 1"
  done <<'S' | store
now OOMKilled 32
before OOMKilled 5
crashed Error 32
S
  is "A container ran out of memory: now app" everyone k8s_pod_name container
}

@test "alerts: the platform's own deploys that are stuck, not a tenant's, a paused one or those on a cluster that is off" {
  while read -r name project health sync server; do
    echo "argocd_app_info{name=\"$name\",project=\"$project\",health_status=\"$health\",sync_status=\"$sync\",dest_server=\"https://$server\"} 1"
  done <<'S' >"$T/rows"
telemetry default Degraded Synced hub
cert-manager default Healthy OutOfSync hub
crossplane default Healthy Synced hub
paused default Suspended Synced hub
c1--org--one--api org--one Degraded OutOfSync on
off--platform default Unknown Unknown off
hangs--platform default Unknown Unknown hangs
S
  for server in hub on off hangs; do
    echo "argocd_cluster_connection_status{server=\"https://$server\"} $([ $server = off ] && echo 0 || echo 1)"
    echo "argocd_cluster_events_total{server=\"https://$server\"} $([ $server = hub ] || [ $server = on ] && echo i || echo 7)"
  done >>"$T/rows"
  store <"$T/rows"
  is "Argo CD can't reach a cluster: https://hangs
Argo CD can't reach a cluster: https://off
One of the platform's own deploys is stuck: cert-manager
One of the platform's own deploys is stuck: telemetry" platform server name
}

@test "alerts: a node whose disk is almost full, or completely" {
  store <<'S'
k8s_node_filesystem_available{k8s_node_name="roomy"} 50
k8s_node_filesystem_capacity{k8s_node_name="roomy"} 100
k8s_node_filesystem_available{k8s_node_name="tight"} 5
k8s_node_filesystem_capacity{k8s_node_name="tight"} 100
k8s_node_filesystem_available{k8s_node_name="full"} 0
k8s_node_filesystem_capacity{k8s_node_name="full"} 100
S
  is "A node is almost full: full
A node is almost full: tight" platform k8s_node_name
}
