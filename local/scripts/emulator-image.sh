#!/usr/bin/env bash
# Build the AWS Emulator image and push it to the local registry.
#
#   emulator-image.sh            reuse the cached RPM pinned in VERSION.lock, build, push
#   REFRESH=1 emulator-image.sh  download LTS/latest again, update VERSION.lock, rebuild
#   PUSH=0 emulator-image.sh     build and tag only (no registry needed); prints the image ref
#
# AWS only publishes LTS/latest (no versioned URLs). To make rebuilds reproducible, the RPM is
# cached outside the repo and VERSION.lock records its sha256 and the emulator's own version.
# The image tag is the version the built binary reports (`aws-emulator --version`).
set -euo pipefail

infra="$(cd "$(dirname "$0")/../.." && pwd)"
dir="$infra/local/images/aws-emulator"
lock="$dir/VERSION.lock"
cache="${XDG_CACHE_HOME:-$HOME/.cache}/stonekey"
REGISTRY="${REGISTRY:-localhost:5050}"
PUSH="${PUSH:-1}"
# The Makefile exports KIND_EXPERIMENTAL_PROVIDER=podman. Standalone, prefer podman when present:
# the docker CLI may point at a Docker Desktop context that isn't running.
RUNTIME="${KIND_EXPERIMENTAL_PROVIDER:-$(command -v podman >/dev/null && echo podman || echo docker)}"
# The image must match the container VM's arch, which on macOS is the host's.
case "$(uname -m)" in arm64|aarch64) arch=aarch64 ;; *) arch=x86_64 ;; esac
url="https://downloads.aws.com/aws-emulator/packages/aws-emulator/LTS/latest/aws-emulator-$arch.rpm"
mkdir -p "$cache"

lock_get() { [ -f "$lock" ] && awk -v k="$1" -F': ' '$1 == k { print $2 }' "$lock" || true; }

sha="$(lock_get "sha256-$arch")"
rpm="$cache/aws-emulator-$arch-${sha:-none}.rpm"

if [ -n "${REFRESH:-}" ] || [ -z "$sha" ] || [ ! -f "$rpm" ]; then
  if [ -n "$sha" ] && [ -z "${REFRESH:-}" ]; then
    echo "note: cached RPM for the locked sha256 is missing, so downloading LTS/latest (it must still match the lock)" >&2
  fi
  tmp="$cache/download-$arch.rpm.part"
  curl -fSL --progress-bar -o "$tmp" "$url" || { rm -f "$tmp"; exit 1; }
  new_sha="$(shasum -a 256 "$tmp" | awk '{print $1}')"
  if [ -n "$sha" ] && [ -z "${REFRESH:-}" ] && [ "$new_sha" != "$sha" ]; then
    echo "error: LTS/latest changed (locked $sha, got $new_sha). Run with REFRESH=1 to accept the new version." >&2
    rm -f "$tmp"; exit 1
  fi
  sha="$new_sha"; rpm="$cache/aws-emulator-$arch-$sha.rpm"; mv "$tmp" "$rpm"
else
  # Guard against a corrupted cache entry.
  [ "$(shasum -a 256 "$rpm" | awk '{print $1}')" = "$sha" ] \
    || { echo "error: $rpm does not match its sha256; delete it and rerun" >&2; exit 1; }
fi

# Build in a scratch context (the RPM never lands in the repo).
ctx="$(mktemp -d)"; trap 'rm -rf "$ctx"' EXIT
cp "$dir/Dockerfile" "$ctx/" && cp "$rpm" "$ctx/aws-emulator.rpm"
local_tag="stonekey/aws-emulator:build"
# shellcheck disable=SC2086
$RUNTIME build -q ${IMAGE_BUILD_ARGS:-} -t "$local_tag" "$ctx" >/dev/null
# `--version` prints "Version: X", "Release date: Y", "Commit: Z".
vout="$($RUNTIME run --rm --entrypoint aws-emulator "$local_tag" --version 2>&1)"
vfield() { echo "$vout" | awk -v k="$1" -F': *' '$1 == k { print $2; exit }'; }
tag="$(vfield Version)"; released="$(vfield 'Release date')"; commit="$(vfield Commit)"
echo "$tag" | grep -qE '^[0-9]+(\.[0-9]+)+$' || { echo "error: could not read the emulator version from: $vout" >&2; exit 1; }

# Rewrite the lock when the sha or the version changed (or it is missing/incomplete).
# Other arches' hashes are kept only while they belong to the same version.
if [ "$(lock_get "sha256-$arch")" != "$sha" ] || [ "$(lock_get tag)" != "$tag" ]; then
  others=""
  if [ "$(lock_get tag)" = "$tag" ]; then
    others="$(grep -E '^sha256-' "$lock" 2>/dev/null | grep -v "^sha256-$arch:" || true)"
  elif [ -f "$lock" ] && grep -E '^sha256-' "$lock" | grep -qv "^sha256-$arch:"; then
    echo "note: version changed, so dropping the other arches' hashes from VERSION.lock (rerun there with REFRESH=1)" >&2
  fi
  {
    echo "# Written by local/scripts/emulator-image.sh. Commit it. REFRESH=1 updates it."
    echo "version: $tag"
    echo "released: $released"
    echo "commit: $commit"
    echo "tag: $tag"
    echo "source: LTS/latest"
    echo "sha256-$arch: $sha"
    [ -z "$others" ] || echo "$others"
    echo "fetched: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  } >"$lock"
fi

image="$REGISTRY/stonekey/aws-emulator:$tag"
$RUNTIME tag "$local_tag" "$image"
if [ "$PUSH" != 0 ]; then
  # The local registry is plain HTTP; podman needs that spelled out, docker treats localhost as insecure.
  case "$RUNTIME" in
    podman) $RUNTIME push -q --tls-verify=false "$image" ;;
    *)      $RUNTIME push -q "$image" >/dev/null ;;
  esac
fi
echo "$image"
