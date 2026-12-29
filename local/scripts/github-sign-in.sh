#!/usr/bin/env bash
# Real GitHub sign-in on the local hub (docs/platform/local.md). LOCAL ONLY: a real hub gets the secret from its cloud.
#   github-sign-in.sh          asks for the OAuth app's ID and secret and for the platform's admins, and keeps them in .local/
#   github-sign-in.sh --apply  puts the secret on the hub, if there is one
set -euo pipefail
infra="$(cd "$(dirname "$0")/../.." && pwd)"
SITE_DIR="${SITE_DIR:-$infra/.local}"; secret="$SITE_DIR/github-client-secret"
HUB="$(yq '.clusters[] | select(.provider == "kind" and .role == "mgmt") | .cluster' "$infra/platform/inventory/clusters.yaml")"
hk() { kubectl --context "kind-$HUB" "$@"; }
die() { echo "error: $*" >&2; exit 1; }

if [ "${1:-}" != --apply ]; then
  read -r -p "Client ID of the GitHub OAuth app: " id
  [[ "$id" =~ ^[A-Za-z0-9._-]+$ ]] || die "that doesn't look like a client ID"
  read -r -s -p "Client secret (not shown): " value; echo
  [[ "$value" =~ ^[A-Za-z0-9_-]{20,}$ ]] || die "that doesn't look like a client secret"
  read -r -p "GitHub names of the platform's admins, with commas: " admins
  [[ "$admins" =~ ^[A-Za-z0-9-]+(,[A-Za-z0-9-]+)*$ ]] || die "names and commas only, like alice,bob"
  (umask 077; mkdir -p "$SITE_DIR"; printf %s "$value" >"$secret"
    printf '# Written by local/scripts/github-sign-in.sh\nexport GITHUB_CLIENT_ID := %s\nexport PLATFORM_ADMINS := %s\n' "$id" "$admins" >"$SITE_DIR/github.mk")
  echo "saved in $SITE_DIR"
fi

[ -s "$secret" ] || exit 0
hk create namespace dex --dry-run=client -o yaml | hk apply -f - >/dev/null
[ "$(hk -n dex get secret github --ignore-not-found -o jsonpath='{.data.client-secret}')" != "$(base64 <"$secret" | tr -d '\n')" ] || exit 0
hk -n dex create secret generic github --from-file=client-secret="$secret" --dry-run=client -o yaml | hk apply -f - >/dev/null
# Dex reads it only when it starts.
[ -z "$(hk -n dex get deploy dex --ignore-not-found -o name)" ] || hk -n dex rollout restart deploy/dex >/dev/null
echo "github sign-in: the secret is on $HUB"
