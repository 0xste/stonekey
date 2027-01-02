#!/usr/bin/env bats
# The platform logs only what is wrong: warnings from what tenants depend on, errors from the rest (docs/platform/observability.md).

# <file> <what sets its level>. "-" for a part that has no such setting.
levels='
platform/hub/addons/argocd.yaml               -
platform/hub/addons/cilium.yaml               logOptions: { level: warn }
platform/hub/addons/cluster-api.yaml          logLevel: 0
platform/hub/addons/cluster-metrics.yaml      extraArgs: ["--log.level=error"]
platform/hub/addons/crossplane.yaml           -
platform/hub/addons/envoy-gateway.yaml        logging: { level: { default: warn } }
platform/hub/addons/kyverno.yaml              logging: { verbosity: 0 }
platform/hub/addons/postgres-operator.yaml    additionalArgs: ["--log-level=warning"]
platform/hub/addons/secrets-store.yaml        -
platform/hub/addons/telemetry-collector.yaml  telemetry: { logs: { level: error } }
platform/hub/addons/tetragon.yaml            -
platform/workload/gateway/gateway.yaml        logging: { level: { default: warn } }
platform/workload/local-storage/local-path.yaml -
platform/workload/traffic-map/proxy.yaml      --request-logging=false
platform/telemetry/agents.yaml                error_log /dev/stderr error;
platform/telemetry/audit.yaml                 telemetry: { logs: { level: error }
platform/telemetry/gateway.yaml               access_log off;
platform/telemetry/grafana.yaml               { name: GF_LOG_LEVEL, value: error }
platform/telemetry/hub-metrics.yaml           telemetry: { logs: { level: error }
platform/telemetry/loki.yaml                  log_level: error
platform/telemetry/mimir.yaml                 log_level: error
platform/telemetry/tempo.yaml                 log_level: error
local/values/argocd-values.yaml               logging: { level: warn }
local/emulators/dex/dex.yaml                  logger: { level: info }
local/emulators/openbao/openbao.yaml          log_level = "warn"
local/scripts/storage.sh                      RUST_LOG=warn
local/storage/aws-emulator.conf               access_log off;
local/storage/s3-compatible.conf              access_log off;
'

@test "log levels: every part is set to warn or error, new ones too" {
  cd "$BATS_TEST_DIRNAME/../../.."
  bad=
  while read -r file setting; do
    [ -z "$file" ] || [ "$setting" = - ] || grep -qF -- "$setting" "$file" || bad="$bad $file: no '$setting'."
  done <<<"$levels"
  for file in $(grep -lE '^ +(- )?chart: |^kind: (Deployment|DaemonSet|StatefulSet)$' platform/hub/addons/*.yaml platform/workload/*/*.yaml platform/telemetry/*.yaml local/emulators/*/*.yaml); do
    grep -q "^$file " <<<"$levels" || bad="$bad $file: not listed here."
  done
  echo "$bad"; [ -z "$bad" ]
}
