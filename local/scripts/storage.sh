#!/usr/bin/env bash
# The local stand-ins for cloud storage, next to the clusters like the registry, so losing the hub loses no bucket. Shared by
# every local cluster, like one cloud account:
#   aws-emulator   for clusters with storage s3 (https://docs.aws.amazon.com/emulator/). Keeps everything in memory
#   s3-compatible  for clusters with storage s3-compatible: Garage (local/storage/garage.toml). Keeps it on a volume
# Each has an nginx in front (local/storage/*.conf), and one address on every cluster: http://<name>.<name>.svc.cluster.local:<port>
#   storage.sh up                start both. One that runs is left alone, as a new one loses its buckets
#   storage.sh wire <hub>        point the hub's Services at them. register-cluster.sh does it for the other clusters
#   storage.sh ip <name>         its address on the network the clusters share. It can change on a restart
#   storage.sh down              remove both, and every bucket
set -euo pipefail
infra="$(cd "$(dirname "$0")/../.." && pwd)"; conf="$infra/local/storage"
RUNTIME="${KIND_EXPERIMENTAL_PROVIDER:-docker}"; REGISTRY="${REGISTRY:-localhost:5050}"
PREFIX="${PREFIX:-stonekey-}"; NETWORK="${NETWORK:-kind}" # its test uses its own
GARAGE=docker.io/dxflrs/garage:v2.6.0
NGINX=docker.io/nginxinc/nginx-unprivileged:1.31-alpine@sha256:b5047b9b76845eac124358373c6852377c52e4b05834a47647e955dd91cb8f1e

running() { [ "$($RUNTIME inspect -f '{{.State.Running}}' "$PREFIX$1" 2>/dev/null || true)" = true ]; }
remove() { $RUNTIME rm -f "$PREFIX$1-proxy" "$PREFIX$1" >/dev/null 2>&1 || true; }

start() { # <name> <its health, seen from the proxy> <options, image and arguments...>
  local name="$1" health="$2"; shift 2
  if ! running "$name" || ! running "$name-proxy"; then
    remove "$name"
    $RUNTIME create --name "$PREFIX$name" --network "$NETWORK" --restart=always --security-opt no-new-privileges --cap-drop ALL "$@" >/dev/null
    [ "$name" != s3-compatible ] || $RUNTIME cp "$conf/garage.toml" "$PREFIX$name:/etc/garage.toml" >/dev/null
    $RUNTIME start "$PREFIX$name" >/dev/null
    $RUNTIME create --name "$PREFIX$name-proxy" --network "container:$PREFIX$name" --restart=always --security-opt no-new-privileges --cap-drop ALL --memory 64m "$NGINX" >/dev/null
    $RUNTIME cp "$conf/$name.conf" "$PREFIX$name-proxy:/etc/nginx/conf.d/default.conf" >/dev/null
    $RUNTIME start "$PREFIX$name-proxy" >/dev/null
  fi
  for _ in $(seq 60); do ! $RUNTIME exec "$PREFIX$name-proxy" wget -qO /dev/null "$health" 2>/dev/null || { echo "storage: $name"; return; }; sleep 1; done
  echo "error: $PREFIX$name doesn't answer" >&2; $RUNTIME logs "$PREFIX$name" 2>&1 | tail -5 >&2; return 1
}

up() {
  local tag; tag="$(awk -F': ' '$1 == "tag" { print $2 }' "$infra/local/images/aws-emulator/VERSION.lock")"
  # No keys: with them on, they change at every start. Only local, as it listens on no port of this machine.
  start aws-emulator http://127.0.0.1:4566/__admin/health --memory 2g "$REGISTRY/stonekey/aws-emulator:$tag" --bind 127.0.0.1 --port 9297 --auth off
  start s3-compatible http://127.0.0.1:3903/health --memory 512m --env-file "$conf/garage.env" -e RUST_LOG=warn -v "${PREFIX}s3-compatible:/var/lib/garage" \
    "$GARAGE" /garage -c /etc/garage.toml server --single-node --default-access-key
}

ip() { $RUNTIME inspect -f "{{(index .NetworkSettings.Networks \"$NETWORK\").IPAddress}}" "$PREFIX$1"; }

wire() { # <hub>
  local name port address
  while read -r name port; do
    address="$(ip "$name")"
    # Headless, with the account ID as a host name: the AWS SDKs put it in front of the address to read a bucket's tags.
    kubectl --context "kind-$1" apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata: { name: $name, labels: { pod-security.kubernetes.io/enforce: restricted } }
---
apiVersion: v1
kind: Service
metadata: { name: $name, namespace: $name }
spec: { clusterIP: None, ports: [{ name: http, port: $port }] }
---
apiVersion: discovery.k8s.io/v1
kind: EndpointSlice
metadata: { name: $name-local, namespace: $name, labels: { kubernetes.io/service-name: $name } }
addressType: IPv4
ports: [{ name: http, port: $port, protocol: TCP }]
endpoints: [{ addresses: ["$address"], hostname: "000000000000" }]
EOF
  done <<<$'aws-emulator 4566\ns3-compatible 3900'
}

down() {
  remove aws-emulator; remove s3-compatible
  $RUNTIME volume rm -f "${PREFIX}s3-compatible" >/dev/null 2>&1 || true
}

case "${1:-}" in up | wire | ip | down) "$@" ;; *) sed -n 's/^#   storage/storage/p' "$0" >&2; exit 2 ;; esac
