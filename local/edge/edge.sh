#!/usr/bin/env bash
# The global edge (local stand-in for Route 53 geolocation / Global Accelerator).
#   edge.sh up     generate the config from the inventory and run it on http://localhost:8088
#   edge.sh down   remove it
#   edge.sh check  validate the generated config with envoy --mode validate (no network needed)
#
#   curl -H 'x-client-geo: EU' http://example-api.example-org--example-service.global.prod.stonekey.localhost:8088/
set -euo pipefail
infra="$(cd "$(dirname "$0")/../.." && pwd)"
RUNTIME="${KIND_EXPERIMENTAL_PROVIDER:-docker}"
IMAGE="docker.io/envoyproxy/envoy:distroless-v1.39.6"
NAME=stonekey-edge
out="$infra/build/edge"

gen() {
  mkdir -p "$out"
  yq -o=json "$infra/platform/inventory/clusters.yaml" >"$out/clusters.json"
  yq -o=json "$infra/platform/inventory/regions.yaml" >"$out/regions.json"
  workers="$(yq '[.nodes[] | select(.role == "worker")] | length' "$infra/local/kind/workload.yaml")"
  python3 "$infra/local/edge/edge-config.py" "$out/clusters.json" "$out/regions.json" "$workers" >"$out/envoy.json"
}

case "${1:?usage: edge.sh up|down|check}" in
  check)
    gen
    $RUNTIME run --rm -v "$out/envoy.json:/etc/envoy/envoy.json:ro" "$IMAGE" --mode validate -c /etc/envoy/envoy.json ;;
  up)
    gen
    $RUNTIME rm -f "$NAME" >/dev/null 2>&1 || true
    $RUNTIME run -d --name "$NAME" --restart=always --network kind \
      -p 127.0.0.1:8088:8088 -p 127.0.0.1:9901:9901 \
      -v "$out/envoy.json:/etc/envoy/envoy.json:ro" "$IMAGE" -c /etc/envoy/envoy.json >/dev/null
    echo "edge: http://<svc>.<ns>.<region|global>.<env>.stonekey.localhost:8088  (admin http://localhost:9901)" ;;
  down)
    $RUNTIME rm -f "$NAME" >/dev/null 2>&1 || true ;;
esac
