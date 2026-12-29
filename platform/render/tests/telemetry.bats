#!/usr/bin/env bats
# The telemetry collector's settings that keep tenants apart (platform/hub/addons/telemetry-collector.yaml).

@test "telemetry: what an app claims is removed before its pod is looked up, and all data goes out under a tenant" {
  f="$BATS_TEST_DIRNAME/../../hub/addons/telemetry-collector.yaml"
  config() { yq -r "explode(.) | .spec.template.spec.source.helm.valuesObject.config | $1" "$f"; }
  # The chart adds its own readers to "logs" and "metrics", so apps' data must not go through those.
  apps="$(config '.service.pipelines | to_entries | .[] | select(.value.receivers // [] | contains(["otlp"])) | .key' | xargs)"
  [ "$apps" = "traces metrics/apps logs/apps" ]
  for p in $apps; do
    [ "$(config ".service.pipelines[\"$p\"].processors | join(\" \")")" = "memory_limiter transform/untrusted k8s_attributes/sender filter/unknown transform/identity partitioning" ]
  done
  for p in logs metrics; do
    [ "$(config ".service.pipelines[\"$p\"].processors | join(\" \")")" = "memory_limiter k8s_attributes/read transform/identity partitioning" ]
  done
  # Batches must not mix tenants either, or one would be stored under another.
  for e in otlp_http otlp_http/logs; do [ "$(config ".exporters[\"$e\"] | .sending_queue.batch.partition.metadata_keys[0] + \" \" + .auth.authenticator")" = "tenant_id headers_setter" ]; done
  [ "$(config '.extensions.headers_setter.headers[0] | .key + " " + .from_context')" = "X-Scope-OrgID tenant_id" ]
}
