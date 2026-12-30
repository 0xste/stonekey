#!/usr/bin/env bash
# Removes every network rule on a local hub, for when one cuts something off (docs/platform/hub-network.md).
#   open-network.sh <hub>              list them, change nothing
#   CONFIRM=yes open-network.sh <hub>  remove them
# Argo CD would put them back at once, so the part of it that deploys is stopped first. Until it runs again nothing is deployed to any
# cluster. What runs keeps running.
set -euo pipefail
infra="$(cd "$(dirname "$0")/../.." && pwd)"; hub="${1:-}"
[ -n "$(C="$hub" yq '.clusters[] | select(.cluster == strenv(C) and .role == "mgmt" and .provider == "kind") | .cluster' "$infra/platform/inventory/clusters.yaml")" ] ||
  { echo "error: '$hub' is not a local hub. Name one: HUB=<hub>" >&2; exit 1; }
h() { kubectl --context "kind-$hub" "$@"; }
controller=argocd-application-controller

rules="$(h get networkpolicies --all-namespaces -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}')"
echo "network rules on $hub:"; echo "${rules:-none}" | sed 's/^/  /'
if [ "${CONFIRM:-}" != yes ]; then echo "would stop Argo CD's deploys and remove these. Run it with CONFIRM=yes"; exit 0; fi

h -n argocd scale statefulset "$controller" --replicas=0 >/dev/null
echo "Argo CD deploys nothing now. When the rules are right in git, this starts it again, and it puts them back:"
echo "  kubectl --context kind-$hub -n argocd scale statefulset $controller --replicas=1"
h -n argocd wait --for=delete pod -l "app.kubernetes.io/name=$controller" --timeout=120s >/dev/null || { echo "error: it still runs, so no rule was removed. Run this again" >&2; exit 1; }
h delete networkpolicies --all --all-namespaces
