#!/usr/bin/env bash
# The key that unlocks the local hub's OpenBao, made once on this machine and put on the hub as a Secret. LOCAL ONLY: a
# real hub uses the cloud's key service. Without this key neither its values nor its backups can be read.
set -euo pipefail
infra="$(cd "$(dirname "$0")/../.." && pwd)"
KEY_DIR="${KEY_DIR:-$infra/build/openbao}"; key="$KEY_DIR/unlock.key"
HUB="$(yq '.clusters[] | select(.provider == "kind" and .role == "mgmt") | .cluster' "$infra/platform/inventory/clusters.yaml")"
hk() { kubectl --context "kind-$HUB" "$@"; }

umask 077; mkdir -p "$KEY_DIR"
hk create namespace openbao --dry-run=client -o yaml | hk apply -f - >/dev/null
on_hub="$(hk -n openbao get secret openbao-unlock --ignore-not-found -o jsonpath='{.data.unlock\.key}')"
if [ ! -s "$key" ]; then
  if [ -n "$on_hub" ]; then base64 -d <<<"$on_hub" >"$key"; else openssl rand -out "$key" 32; fi
fi
if [ -z "$on_hub" ]; then
  hk -n openbao create secret generic openbao-unlock --from-file=unlock.key="$key" >/dev/null
elif [ "$(base64 <"$key" | tr -d '\n')" != "$on_hub" ]; then
  echo "error: $key is not the one $HUB uses. Move it away, and run this again to get the hub's" >&2; exit 1
fi
echo "openbao: its key is in $key and on $HUB"
