#!/usr/bin/env bash
# Build local/images/<name> and push it to the local registry. The tag is a hash of the build
# context, so identical inputs always give the same tag (no `latest`).
#
#   build-image.sh <name>    prints the pushed image ref
set -euo pipefail
infra="$(cd "$(dirname "$0")/../.." && pwd)"
name="${1:?usage: build-image.sh <name>}"
ctx="$infra/local/images/$name"
[ -f "$ctx/Dockerfile" ] || { echo "error: $ctx/Dockerfile not found" >&2; exit 1; }
REGISTRY="${REGISTRY:-localhost:5050}"
RUNTIME="${KIND_EXPERIMENTAL_PROVIDER:-docker}"

tag="$(cd "$ctx" && find . -type f | LC_ALL=C sort | xargs shasum -a 256 | shasum -a 256 | cut -c1-12)"
ref="$REGISTRY/stonekey/$name:$tag"
if ! curl -fsS -o /dev/null "http://$REGISTRY/v2/stonekey/$name/manifests/$tag" \
       -H 'Accept: application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json' 2>/dev/null; then
  # IMAGE_BUILD_ARGS: optional site-specific build flags (see .local/local.mk in the Makefile).
  # shellcheck disable=SC2086
  $RUNTIME build -q ${IMAGE_BUILD_ARGS:-} -t "$ref" "$ctx" >/dev/null
  $RUNTIME push -q --tls-verify=false "$ref" >/dev/null 2>&1 || $RUNTIME push "$ref" >/dev/null
fi
echo "$ref"
