#!/usr/bin/env bash
# Local OCI registry shared by every local KIND cluster (hub and workload). Based on the upstream
# KIND local-registry recipe.
#   up   - start the registry container and join it to the `kind` network
#   wire - tell containerd on every node of CLUSTER_NAME about it and expose it to pods as a Service
#   down - remove the registry container
set -euo pipefail
# Never the current context: the kubeconfig also holds production clusters.
KUBECTX="${KUBECTX:-kind-${CLUSTER_NAME:-stonekey}}"
kc() { kubectl --context "$KUBECTX" "$@"; }

CLUSTER="${CLUSTER_NAME:-stonekey}"
REG_NAME="${REG_NAME:-stonekey-registry}"
REG_PORT="${REG_PORT:-5050}"
REG_IP="10.96.50.50"   # its Service, the same on every cluster: Kyverno reads a signature without TLS only from a private IP
REG_IMAGE="docker.io/library/registry:2.8.3"
RUNTIME="${KIND_EXPERIMENTAL_PROVIDER:-docker}"

up() {
  if [ "$($RUNTIME inspect -f '{{.State.Running}}' "$REG_NAME" 2>/dev/null || true)" != "true" ]; then
    $RUNTIME rm -f "$REG_NAME" >/dev/null 2>&1 || true
    # Storage lives on a named volume, so artifacts and images survive `make down`.
    $RUNTIME run -d --restart=always -p "127.0.0.1:${REG_PORT}:5000" \
      -v "${REG_NAME}-data:/var/lib/registry" --name "$REG_NAME" "$REG_IMAGE" >/dev/null
  fi
  # kind creates its network with the first cluster; until then there is nothing to join (images come first).
  if $RUNTIME network inspect kind >/dev/null 2>&1 &&
     ! grep -q '"kind"' <<<"$($RUNTIME inspect -f '{{json .NetworkSettings.Networks}}' "$REG_NAME")"; then
    $RUNTIME network connect kind "$REG_NAME"
  fi
  echo "registry: localhost:${REG_PORT}"
}

wire() {
  # Nodes: pulls of localhost:<port>/... and <Service IP>:5000/... go to the registry container over the kind network.
  for node in $(kind get nodes --name "$CLUSTER"); do
    for host in "localhost:${REG_PORT}" "${REG_IP}:5000"; do
      $RUNTIME exec "$node" mkdir -p "/etc/containerd/certs.d/$host"
      printf '[host."http://%s:5000"]\n' "$REG_NAME" \
        | $RUNTIME exec -i "$node" cp /dev/stdin "/etc/containerd/certs.d/$host/hosts.toml"
    done
  done

  # Pods: CoreDNS can't resolve container names, so point a selectorless Service at the
  # registry's IP on the kind network. The IP is re-read each time this runs.
  local ip
  ip="$($RUNTIME inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' "$REG_NAME")"
  # A Service can't change its IP, and one from an older version has another.
  [ "$(kc -n kube-system get service oci-registry --ignore-not-found -o jsonpath='{.spec.clusterIP}')" = "$REG_IP" ] ||
    kc -n kube-system delete service oci-registry --ignore-not-found
  kc apply -f - <<EOF
apiVersion: v1
kind: Service
metadata:
  name: oci-registry
  namespace: kube-system
spec:
  clusterIP: ${REG_IP}
  ports:
    - name: http
      port: 5000
      targetPort: 5000
---
apiVersion: discovery.k8s.io/v1
kind: EndpointSlice
metadata:
  name: oci-registry-1
  namespace: kube-system
  labels:
    kubernetes.io/service-name: oci-registry
addressType: IPv4
ports:
  - name: http
    port: 5000
    protocol: TCP
endpoints:
  - addresses: ["${ip}"]
---
# KEP-1755: lets tooling discover the local registry.
apiVersion: v1
kind: ConfigMap
metadata:
  name: local-registry-hosting
  namespace: kube-public
data:
  localRegistryHosting.v1: |
    host: "localhost:${REG_PORT}"
    hostFromClusterNetwork: "${REG_NAME}:5000"
EOF
}

down() {
  $RUNTIME rm -f "$REG_NAME" >/dev/null 2>&1 || true
  # PURGE=1 also drops the stored artifacts and images.
  if [ -n "${PURGE:-}" ]; then $RUNTIME volume rm -f "${REG_NAME}-data" >/dev/null 2>&1 || true; fi
}

"${1:?usage: registry.sh up|wire|down}"
