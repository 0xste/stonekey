#!/usr/bin/env bash
# Lets people sign in to the local hub's OpenBao through Dex (local/emulators/dex). It opens nothing: each tenant's setup adds
# its own roles. Those need this first, so a new hub that already has tenants in git is never healthy without it.
set -euo pipefail
infra="$(cd "$(dirname "$0")/../.." && pwd)"
HUB="$(yq '.clusters[] | select(.provider == "kind" and .role == "mgmt") | .cluster' "$infra/platform/inventory/clusters.yaml")"
hk() { kubectl --context "kind-$HUB" "$@"; }

# Argo CD installs both, after this starts.
for app in dex openbao; do
  for _ in $(seq 120); do ! hk -n "$app" get deployment "$app" >/dev/null 2>&1 || break; sleep 5; done
  hk -n "$app" rollout status "deployment/$app" --timeout=5m >/dev/null
done
hk -n openbao exec deploy/openbao -- sh -ec '
  bao auth list -format=json | grep -q "\"oidc/\"" || bao auth enable -listing-visibility=unauth oidc
  bao write auth/oidc/config oidc_discovery_url=http://dex.localhost:5556 oidc_client_id=openbao oidc_client_secret=local-only' >/dev/null
echo "openbao: people can sign in"
