#!/usr/bin/env bash
# Switches a service off on this laptop, and on again: its pods go, its claims and their data stay (docs/platform/where-a-service-runs.md).
#   service.sh off|on <org>/<repo>/<service>
# The list is .local/services-off, which `make publish-platform` reads. So a service stays off after a delivery or a restart.
set -euo pipefail
way="$1" service="$(tr '[:upper:]' '[:lower:]' <<<"${2:-}")"
cd "$(dirname "$0")/../.."
list=.local/services-off; mkdir -p .local; touch "$list"
hub="$(yq '.clusters[] | select(.provider == "kind" and .role == "mgmt") | .cluster' platform/inventory/clusters.yaml)"
IFS=/ read -r org repo name <<<"$service"
apps() { kubectl --context "kind-$hub" -n argocd get applications -l "stonekey.xyz/component=service$1" -o jsonpath='{range .items[*]}{.metadata.labels.stonekey\.xyz/namespace}/{.metadata.labels.stonekey\.xyz/service}{"\n"}{end}' | sed 's#--#/#' | sort -u; }
this=",stonekey.xyz/namespace=$org--$repo,stonekey.xyz/service=$name"
die() { echo "error: $*. Running: $(apps "" | xargs). Off: $(xargs <"$list")" >&2; exit 1; }

case "$way" in
  off)
    ! grep -qxF "$service" "$list" || die "$service is off already"
    [ -n "$name" ] && [ -n "$(apps "$this")" ] || die "SERVICE: '$service' isn't running here"
    echo "$service" >>"$list" ;;
  on)
    grep -qxF "$service" "$list" || die "SERVICE: '$service' isn't off"
    left="$(grep -vxF "$service" "$list" || true)"; echo "$left" | sed '/^$/d' >"$list" ;;
  *) die "use off or on" ;;
esac
# Publish the rest as it is now. Without these, publishing would also turn GitHub's services or telemetry on or off.
now() { if ls build/gitops/platform/$1 >/dev/null 2>&1; then echo on; else echo off; fi; }
FROM_GITHUB="$(now hub/from-github.yaml)" TELEMETRY="$(now telemetry)" TELEMETRY_AGENTS="$(now telemetry/agents.yaml)" TETRAGON="$(now tetragon)" \
  make --no-print-directory publish-platform
for _ in $(seq 60); do
  found="$(apps "$this")"
  if [ "$way" = off ] && [ -z "$found" ]; then echo "$service is off. Its claims and their data stay"; exit 0; fi
  if [ "$way" = on ] && [ -n "$found" ]; then echo "$service is on again, and starting"; exit 0; fi
  sleep 3
done
echo "error: the hub didn't follow in 3 minutes: kubectl --context kind-$hub -n argocd get applications" >&2; exit 1
