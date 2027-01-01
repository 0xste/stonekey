#!/usr/bin/env bash
# The platform's own images (platform/images) in the local registry, signed with a key made on this machine. GitHub signs
# the real ones without a key, which can't be done here. Only KIND clusters trust this key (stonekey publish).
# shortcut: a copy of the maker's image, because a build here has another digest every time. Copy ours once GitHub builds it.
set -euo pipefail
infra="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=gitops-init.sh
. "$infra/local/scripts/gitops-init.sh"
SIGNING_DIR="$(dirname "$GITOPS_DIR")/signing" # stonekey publish looks there too
REGISTRY="${REGISTRY:-localhost:5050}"
export COSIGN_PASSWORD=""   # not a secret worth guarding: it opens nothing outside this machine's KIND clusters

if [ ! -s "$SIGNING_DIR/cosign.key" ]; then
  mkdir -p "$SIGNING_DIR"; chmod 700 "$SIGNING_DIR"
  (cd "$SIGNING_DIR" && cosign generate-key-pair 2>/dev/null)
fi
for dir in "$infra"/platform/images/*/; do
  from="$(sed -n 's/^FROM //p' "$dir/Dockerfile" | tail -1)"
  image="$REGISTRY/stonekey/$(basename "$dir")"; ref="$image@${from##*@}"
  if ! cosign verify --key "$SIGNING_DIR/cosign.pub" --insecure-ignore-tlog=true "$ref" >/dev/null 2>&1; then
    crane copy --jobs 2 "$from" "$image:local" >/dev/null   # public registries refuse many requests at once
    cosign sign --yes --key "$SIGNING_DIR/cosign.key" --use-signing-config=false --tlog-upload=false "$ref" >/dev/null
  fi
  echo "$ref"
done
