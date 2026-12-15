#!/usr/bin/env bash
# Register a kind workload cluster with the hub (gitops-bridge style), or remove it.
#
#   register-cluster.sh <cluster>            register (idempotent; re-run after a cluster is recreated)
#   register-cluster.sh --remove <cluster>   deregister, leaving the hub's objects for it orphaned
#
# On the hub (context kind-<hub>, never the current context):
#   argocd/cluster-<cluster>               Argo CD cluster Secret: server https://<cluster>-control-plane:6443
#                                          (Podman DNS on the kind network), labels
#                                          stonekey.xyz/{role=workload,env,region,provider,cluster}.
#                                          The hub's ApplicationSets select clusters by these labels.
#   crossplane-system/kubeconfig-<cluster> kubeconfig for provider-kubernetes. Its ClusterProviderConfig
#                                          (name <cluster>) is in git: platform/hub/environments/<cluster>.yaml.
# On the workload cluster (context kind-<cluster>), selectorless Services to the hub's NodePorts, so
# workloads use the same endpoints as the hub (the cluster's EnvironmentConfig storageEndpoint):
#   aws-emulator/aws-emulator              -> <hub node>:30566  http://aws-emulator.aws-emulator.svc.cluster.local:4566
#   s3-compatible/s3-compatible            -> <hub node>:30900  http://s3-compatible.s3-compatible.svc.cluster.local:3900
# Both are written for every cluster (cheap, and nothing goes stale if its storage changes); only
# the one matching its storage (s3 or s3-compatible) is used.
#
# LOCAL ONLY: both credentials are KIND's cluster-admin client certificate. A real target registers
# clusters with a scoped identity (IRSA/Pod Identity for Argo CD, a namespaced role for provider-kubernetes).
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
  echo "deregistered $cluster from $HUB"
  exit 0
fi

kubeconfig="$(kind get kubeconfig --internal --name "$cluster")"
kv() { echo "$kubeconfig" | yq "$1"; }
server="$(kv '.clusters[0].cluster.server')"          # https://<cluster>-control-plane:6443
ca="$(kv '.clusters[0].cluster."certificate-authority-data"')"
cert="$(kv '.users[0].user."client-certificate-data"')"
key="$(kv '.users[0].user."client-key-data"')"
config="$(CA="$ca" CERT="$cert" KEY="$key" yq -n -o=json -I=0 \
  '.tlsClientConfig.caData = strenv(CA) | .tlsClientConfig.certData = strenv(CERT) | .tlsClientConfig.keyData = strenv(KEY)')"

hk create namespace crossplane-system --dry-run=client -o yaml | hk apply -f - >/dev/null
SERVER="$server" CONFIG="$config" CLUSTER="$cluster" ENV="$env" REGION="$region" yq -n '
  .apiVersion = "v1" | .kind = "Secret"
  | .metadata.name = "cluster-" + strenv(CLUSTER) | .metadata.namespace = "argocd"
  | .metadata.labels."argocd.argoproj.io/secret-type" = "cluster"
  | .metadata.labels."stonekey.xyz/role" = "workload"
  | .metadata.labels."stonekey.xyz/env" = strenv(ENV)
  | .metadata.labels."stonekey.xyz/region" = strenv(REGION)
  | .metadata.labels."stonekey.xyz/provider" = "kind"
  | .metadata.labels."stonekey.xyz/cluster" = strenv(CLUSTER)
  | .stringData.name = strenv(CLUSTER) | .stringData.server = strenv(SERVER) | .stringData.config = strenv(CONFIG)
' | hk apply -f - >/dev/null
hk -n crossplane-system create secret generic "kubeconfig-$cluster" --from-literal=kubeconfig="$kubeconfig" \
  --dry-run=client -o yaml | hk apply -f - >/dev/null

# Storage servers for workloads on this cluster: same Service name and port as on the hub, backed
# by the hub node's NodePort. The hub's IP is re-read each time this runs (it can change on restart).
hub_ip="$($RUNTIME inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' "$HUB-control-plane")"
forward() { # <namespace/service name> <service port> <hub node port>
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
  - addresses: ["$hub_ip"]
EOF
}
forward aws-emulator 4566 30566
forward s3-compatible 3900 30900
echo "registered $cluster ($env/$region) with $HUB: $server, aws-emulator via $hub_ip:30566, s3-compatible via $hub_ip:30900"
