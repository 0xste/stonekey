#!/usr/bin/env bash
# Register a local workload cluster with the hub, or remove it.
#
#   register-cluster.sh <cluster>            register (repeatable; run it again after recreating a cluster)
#   register-cluster.sh --remove <cluster>   deregister, leaving the hub's objects for it in place
#
# On the hub: an Argo CD cluster Secret, whose labels the ApplicationSets select on, and a kubeconfig for
# Crossplane's provider-kubernetes.
# In OpenBao on the hub: the cluster's public key, to check who asks for a secret.
# On the workload cluster: Services pointing at OpenBao and Dex on the hub, and at the local storage, so workloads use the
# same address as the hub. Both kinds of storage are always there; the cluster's storage decides which one is used.
#
# LOCAL ONLY: both are cluster admins, each under its own name, so the audit trail can tell them from a person. A real target needs an identity with
# only the rights Argo CD and provider-kubernetes use.
set -euo pipefail
infra="$(cd "$(dirname "$0")/../.." && pwd)"
INVENTORY="${INVENTORY:-$infra/platform/inventory/clusters.yaml}"
RUNTIME="${KIND_EXPERIMENTAL_PROVIDER:-docker}"
HUB="$(yq '.clusters[] | select(.provider == "kind" and .role == "mgmt") | .cluster' "$INVENTORY")"
hk() { kubectl --context "kind-$HUB" "$@"; }

remove=""
[ "${1:-}" = "--remove" ] && { remove=1; shift; }
cluster="${1:?usage: register-cluster.sh [--remove] <cluster>}"
sel='.clusters[] | select(.provider == "kind" and (.role // "workload") == "workload" and .cluster == strenv(C))'
env="$(C="$cluster" yq "$sel | .env" "$INVENTORY")"
region="$(C="$cluster" yq "$sel | .region" "$INVENTORY")"
without="$(C="$cluster" yq "$sel | .without // [] | join(\" \")" "$INVENTORY")"
[ -n "$env" ] || { echo "error: $cluster is not a kind workload cluster in $INVENTORY" >&2; exit 1; }

if [ -n "$remove" ]; then
  # Dropping the cluster Secret makes the ApplicationSets delete this cluster's Applications. Their
  # resources finalizer would wait forever on a cluster that's gone, so strip it: hub objects (claims)
  # stay orphaned and are adopted again when the cluster is re-registered.
  hk -n argocd delete secret "cluster-$cluster" --ignore-not-found >/dev/null
  hk -n crossplane-system delete secret "kubeconfig-$cluster" --ignore-not-found >/dev/null
  for app in $(hk -n argocd get applications -l "stonekey.xyz/cluster=$cluster" -o name 2>/dev/null); do
    hk -n argocd patch "$app" --type merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
  done
  # Argo CD remembers what runs on a cluster by its address. One made again under this name has the same address, and
  # would never get anything it thinks is there. Only a restart makes it forget.
  hk -n argocd delete pod -l app.kubernetes.io/name=argocd-application-controller --ignore-not-found >/dev/null
  echo "deregistered $cluster from $HUB"
  exit 0
fi

# By label, as the machines the hub makes have names of their own.
node="$($RUNTIME ps --filter "label=io.x-k8s.kind.cluster=$cluster" --filter label=io.x-k8s.kind.role=control-plane --format '{{.Names}}' | head -1)"
[ -n "$node" ] || { echo "error: $cluster has no control plane running" >&2; exit 1; }
server="https://$node:6443"
# In front of a cluster the hub made is a load balancer, with a port of its own (cli/internal/publish/templates/class.yaml.tmpl).
! $RUNTIME container inspect "$cluster-lb" >/dev/null 2>&1 || server="https://$cluster-lb:7443"
# KIND's kubeconfig, but signed in as <name>.
as() { SERVER="$server" USER="$($RUNTIME exec "$node" kubeadm kubeconfig user --client-name "$1" --org kubeadm:cluster-admins 2>/dev/null | yq -o=json -I0 '.users[0].user')" \
  yq '.users[0].user = env(USER) | .clusters[0].cluster.server = strenv(SERVER)' <<<"$(kind get kubeconfig --internal --name "$cluster")"; }
kubeconfig="$(as argocd)"
kv() { echo "$kubeconfig" | yq "$1"; }
ca="$(kv '.clusters[0].cluster."certificate-authority-data"')"
cert="$(kv '.users[0].user."client-certificate-data"')"
key="$(kv '.users[0].user."client-key-data"')"
config="$(CA="$ca" CERT="$cert" KEY="$key" yq -n -o=json -I=0 \
  '.tlsClientConfig.caData = strenv(CA) | .tlsClientConfig.certData = strenv(CERT) | .tlsClientConfig.keyData = strenv(KEY)')"

hk create namespace crossplane-system --dry-run=client -o yaml | hk apply -f - >/dev/null
SERVER="$server" CONFIG="$config" CLUSTER="$cluster" ENV="$env" REGION="$region" WITHOUT="$without" yq -n '
  .apiVersion = "v1" | .kind = "Secret"
  | .metadata.name = "cluster-" + strenv(CLUSTER) | .metadata.namespace = "argocd"
  | .metadata.labels."argocd.argoproj.io/secret-type" = "cluster"
  | .metadata.labels."stonekey.xyz/role" = "workload"
  | .metadata.labels."stonekey.xyz/env" = strenv(ENV)
  | .metadata.labels."stonekey.xyz/region" = strenv(REGION)
  | .metadata.labels."stonekey.xyz/provider" = "kind"
  | .metadata.labels."stonekey.xyz/cluster" = strenv(CLUSTER)
  | .metadata.labels += (strenv(WITHOUT) | split(" ") | map(select(. != "")) | map({"key": "stonekey.xyz/without-" + ., "value": "true"}) | from_entries)
  | .stringData.name = strenv(CLUSTER) | .stringData.server = strenv(SERVER) | .stringData.config = strenv(CONFIG)
' | hk apply -f - >/dev/null
hk -n crossplane-system create secret generic "kubeconfig-$cluster" --from-literal=kubeconfig="$(as crossplane)" \
  --dry-run=client -o yaml | hk apply -f - >/dev/null

# OpenBao checks a namespace's token with this cluster's public key, so it never calls the cluster. This alone
# opens nothing: each secret claim adds a role of its own.
$RUNTIME exec "$node" cat /etc/kubernetes/pki/sa.pub |
  hk -n openbao exec -i deploy/openbao -- env C="$cluster" sh -ec '
    bao auth list -format=json | grep -q "\"$C/\"" || bao auth enable -path="$C" jwt
    bao write "auth/$C/config" jwt_validation_pubkeys=-' >/dev/null

# Servers outside this cluster for its workloads: same Service name and port as on the hub, backed by the hub node's
# NodePort, or by the storage next to the clusters. The addresses are re-read each time this runs (they can change on restart).
hub_ip="$($RUNTIME inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' "$HUB-control-plane")"
forward() { # <namespace/service name> <service port> <port there> [address, if not the hub]
  kubectl --context "kind-$cluster" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: $1
---
apiVersion: v1
kind: Service
metadata:
  name: $1
  namespace: $1
spec:
  ports:
    - { name: http, port: $2, targetPort: $3 }
---
apiVersion: discovery.k8s.io/v1
kind: EndpointSlice
metadata:
  name: $1-hub
  namespace: $1
  labels:
    kubernetes.io/service-name: $1
addressType: IPv4
ports:
  - { name: http, port: $3, protocol: TCP }
endpoints:
  - addresses: ["${4:-$hub_ip}"]
EOF
}
forward openbao 8200 30820
storage="$infra/local/scripts/storage.sh"
forward aws-emulator 4566 4566 "$("$storage" ip aws-emulator)"
forward s3-compatible 3900 3900 "$("$storage" ip s3-compatible)"
forward telemetry 4318 30318
forward dex 5556 30556
echo "registered $cluster ($env/$region) with $HUB: $server, openbao via $hub_ip:30820"
