#!/usr/bin/env bats
# What alerts are measured with lands under the tenant it is about: how requests end, from Envoy
# and the state of its objects, from Kubernetes (platform/hub/addons/telemetry-collector.yaml), and of deploys and claims, from Argo CD (platform/telemetry/hub-metrics.yaml).
# The shipped settings in a real collector. Stand-ins: a page with each one's numbers, and a second collector as the hub.

setup() {
  INFRA="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"; RUNTIME="${KIND_EXPERIMENTAL_PROVIDER:-docker}"; n="sk-metrics-$$-$BATS_TEST_NUMBER"; T="$BATS_TEST_TMPDIR"
  values="$(yq 'explode(.) | .spec.template.spec.source.helm.valuesObject' "$INFRA/platform/hub/addons/telemetry-collector.yaml")"
  image="$(yq '.image | .repository + ":" + .tag' <<<"$values")"
  cat >"$T/hub.yaml" <<'Y'
receivers: { otlp: { protocols: { http: { endpoint: "0.0.0.0:4318", include_metadata: true } } } }
processors: { attributes: { actions: [{ key: stored_under, from_context: metadata.x-scope-orgid, action: upsert }] } }
exporters: { debug: { verbosity: detailed } }
service: { pipelines: { metrics: { receivers: [otlp], processors: [attributes], exporters: [debug] } } }
Y
  "$RUNTIME" network create "$n" >/dev/null
}
teardown() { "$RUNTIME" rm -f "$n" "$n-hub" "$n-page" >/dev/null 2>&1 || true; "$RUNTIME" network rm "$n" >/dev/null 2>&1 || true; }

run_with() { # <the page's path>: node.yaml reads page.txt from http://page:8080
  "$RUNTIME" create --name "$n-page" --network "$n" --network-alias page --user 0 --entrypoint sh "$(yq 'select(.kind == "Deployment") | .spec.template.spec.containers[0].image' "$INFRA/platform/telemetry/gateway.yaml")" \
    -c "mkdir -p /usr/share/nginx/html$(dirname "$1") && cp /page.txt /usr/share/nginx/html$1 && exec nginx -g 'daemon off; user root;'" >/dev/null
  "$RUNTIME" cp "$T/page.txt" "$n-page:/page.txt"; "$RUNTIME" start "$n-page" >/dev/null
  "$RUNTIME" create --name "$n-hub" --network "$n" --network-alias hub "$image" --config=/c.yaml >/dev/null; "$RUNTIME" cp "$T/hub.yaml" "$n-hub:/c.yaml"; "$RUNTIME" start "$n-hub" >/dev/null
  "$RUNTIME" create --name "$n" --network "$n" "$image" --config=/c.yaml >/dev/null; "$RUNTIME" cp "$T/node.yaml" "$n:/c.yaml"; "$RUNTIME" start "$n" >/dev/null
}
# "<tenant it is stored under>: <service> <these labels' values>" for each number the hub got that has the first label. The
# others are the collector's own, such as whether it could read the page.
got() { "$RUNTIME" logs "$n-hub" 2>&1 | awk -v want="$1" '
  function val() { v = $0; sub(/.*Str\(/, "", v); sub(/\)$/, "", v); return v }
  /^Resource attributes:/ { flush(); service = "-" } /-> service.name: / { service = val() }
  /^NumberDataPoints/ { flush() } /^Value: / { l["value"] = $2 } /^ +-> [a-z_.]+: Str/ { key = $2; sub(/:$/, "", key); l[key] = val() }
  function flush(  k, i, o) { k = split(want, w, " "); if (w[1] in l) { o = l["stored_under"] ": " service; for (i = 1; i <= k; i++) o = o " " l[w[i]]; print o } delete l }
  END { flush() }' | sort -u; }
until_got() { for _ in $(seq 40); do [ "$(got "$1")" != "$2" ] || return 0; sleep 1; done; diff <(echo "$2") <(got "$1"); "$RUNTIME" logs "$n" 2>&1 | tail -5; return 1; }

@test "metrics: how requests end is kept under the tenant whose service answered" {
  yq '.config | {"receivers": {"prometheus": .receivers["prometheus/edge"]}, "processors": (.processors | pick(["transform/edge", "groupbyattrs/edge", "filter/unknown", "transform/identity", "partitioning"])),
    "extensions": {"headers_setter": .extensions.headers_setter}, "exporters": {"otlp_http": .exporters.otlp_http},
    "service": {"extensions": ["headers_setter"], "pipelines": {"metrics": {"receivers": ["prometheus"], "processors": (.service.pipelines["metrics/edge"].processors - ["memory_limiter"]), "exporters": ["otlp_http"]}}}}
    | .receivers.prometheus.config.scrape_configs[0] |= (del(.kubernetes_sd_configs, .relabel_configs) | .static_configs = [{"targets": ["page:8080"]}] | .scrape_interval = "2s" | .scrape_timeout = "2s")' <<<"$values" |
    sed -E 's#\{\{ .values.endpoint \}\}#http://hub:4318#; s#\{\{[^}]*\}\}#here#g' >"$T/node.yaml"
  cat >"$T/page.txt" <<'P'
# TYPE envoy_cluster_upstream_rq_xx counter
envoy_cluster_upstream_rq_xx{envoy_response_code_class="2",envoy_cluster_name="httproute/org--one/api/rule/0"} 40
envoy_cluster_upstream_rq_xx{envoy_response_code_class="5",envoy_cluster_name="httproute/org--one/api/rule/0"} 2
envoy_cluster_upstream_rq_xx{envoy_response_code_class="5",envoy_cluster_name="httproute/org--two/web/rule/0"} 7
envoy_cluster_upstream_rq_xx{envoy_response_code_class="2",envoy_cluster_name="httproute/stonekey-gateway/healthz/rule/0"} 1
envoy_cluster_upstream_rq_xx{envoy_response_code_class="2",envoy_cluster_name="xds_cluster"} 9
# TYPE envoy_cluster_upstream_rq_total counter
envoy_cluster_upstream_rq_total{envoy_cluster_name="httproute/org--one/api/rule/0"} 42
P
  run_with /stats/prometheus
  until_got envoy_response_code_class "org--one: api 2
org--one: api 5
org--two: web 5
platform: healthz 2"
}

@test "metrics: what Kubernetes knows about an object is kept under the tenant it belongs to" {
  yq '.config | {"receivers": {"prometheus": .receivers["prometheus/state"]}, "processors": (.processors | pick(["transform/state", "groupbyattrs/state", "transform/identity", "partitioning"])),
    "extensions": {"headers_setter": .extensions.headers_setter}, "exporters": {"otlp_http": .exporters.otlp_http},
    "service": {"extensions": ["headers_setter"], "pipelines": {"metrics": {"receivers": ["prometheus"], "processors": (.service.pipelines["metrics/state"].processors - ["memory_limiter"]), "exporters": ["otlp_http"]}}}}
    | .receivers.prometheus.config.scrape_configs[0] |= (del(.kubernetes_sd_configs, .relabel_configs) | .static_configs = [{"targets": ["page:8080"], "labels": {"cluster": "here"}}] | .scrape_interval = "2s" | .scrape_timeout = "2s")' <<<"$values" |
    sed -E 's#\{\{ .values.endpoint \}\}#http://hub:4318#; s#\{\{[^}]*\}\}#here#g' >"$T/node.yaml"
  cat >"$T/page.txt" <<'P'
# TYPE kube_deployment_spec_replicas gauge
kube_deployment_spec_replicas{namespace="org--one",deployment="api"} 2
kube_deployment_spec_replicas{namespace="org--two",deployment="web"} 1
kube_deployment_spec_replicas{namespace="kyverno",deployment="kyverno"} 1
# TYPE kube_pod_container_status_waiting_reason gauge
kube_pod_container_status_waiting_reason{namespace="org--one",pod="api-1",container="app",reason="ImagePullBackOff"} 1
P
  run_with /metrics
  until_got "namespace reason deployment cluster" "org--one: api org--one  api here
org--one: kube-state-metrics org--one ImagePullBackOff  here
org--two: web org--two  web here
platform: kyverno kyverno  kyverno here"
}

@test "metrics: the state of deploys and claims is kept under the tenant they belong to" {
  yq 'select(.kind == "ConfigMap") | .data."config.yaml"' "$INFRA/platform/telemetry/hub-metrics.yaml" |
    yq '.exporters.otlp_http.endpoint = "http://hub:4318" | .receivers.prometheus.config.scrape_configs |= [.[] | select(.job_name == "argocd")] | .receivers.prometheus.config.scrape_configs[0] |= (.static_configs = [{"targets": ["page:8080"]}] | .scrape_interval = "2s" | .scrape_timeout = "2s")' >"$T/node.yaml"
  cat >"$T/page.txt" <<'P'
# TYPE argocd_app_info gauge
argocd_app_info{autosync_enabled="true",dest_namespace="org--one",health_status="Degraded",name="dev-1--org--one--api",namespace="argocd",project="org--one",repo="r",sync_status="Synced"} 1
argocd_app_info{autosync_enabled="true",dest_namespace="org--one",health_status="Progressing",name="dev-1--org--one--api--claims",namespace="argocd",project="org--one.claims",repo="r",sync_status="OutOfSync"} 1
argocd_app_info{autosync_enabled="true",dest_namespace="org--two",health_status="Healthy",name="dev-1--org--two",namespace="argocd",project="default",repo="r",sync_status="Synced"} 1
# TYPE argocd_app_reconcile_count counter
argocd_app_reconcile_count{project="org--one"} 5
P
  run_with /metrics
  until_got "name health_status sync_status" "org--one: argocd dev-1--org--one--api Degraded Synced
org--one: argocd dev-1--org--one--api--claims Progressing OutOfSync
platform: argocd dev-1--org--two Healthy Synced"
}

@test "metrics: whether OpenBao answers, and when certificates end, are the platform's" {
  yq 'select(.kind == "ConfigMap") | .data."config.yaml"' "$INFRA/platform/telemetry/hub-metrics.yaml" |
    yq '.exporters.otlp_http.endpoint = "http://hub:4318" | .receivers.prometheus.config.scrape_configs |= [.[] | select(.job_name == "cert-manager")] | .receivers.prometheus.config.scrape_configs[0] |= (.static_configs = [{"targets": ["page:8080"]}] | .scrape_interval = "2s" | .scrape_timeout = "2s")
      | .receivers.http_check.collection_interval = "2s" | .receivers.http_check.targets = [{"endpoint": "http://page:8080/metrics", "timeout": "1s"}, {"endpoint": "http://page:8081/metrics", "timeout": "1s"}]' >"$T/node.yaml"
  cat >"$T/page.txt" <<'P'
# TYPE certmanager_certificate_expiration_timestamp_seconds gauge
certmanager_certificate_expiration_timestamp_seconds{issuer_group="",issuer_kind="Issuer",issuer_name="capi-selfsigned-issuer",name="capi-serving-cert",namespace="capi-system"} 1.8e+09
# TYPE certmanager_clock_time_seconds_gauge gauge
certmanager_clock_time_seconds_gauge{name="not asked for"} 1
P
  run_with /metrics
  until_got "name namespace" "platform: cert-manager capi-serving-cert capi-system"
  # Nothing listens on the second one: then no answer is a good one.
  until_got "http.status_class http.url value" "$(for c in 1 2 3 4 5; do echo "platform: - ${c}xx http://page:8080/metrics $((c == 2))"; echo "platform: - ${c}xx http://page:8081/metrics 0"; done | sort)"
}
