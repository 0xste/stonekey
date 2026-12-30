#!/usr/bin/env bash
# Checks manifests against Kubernetes' own schemas: for the version we run, and for the next one, so an API that goes away is found
# before the upgrade (docs/platform/upgrades/scenarios.md).
#
#   check-schemas.sh <file or folder>...
#
# Custom kinds have no published schema and are skipped, by their group. Never use -ignore-missing-schemas for that: then a removed API passes too.
set -euo pipefail
versions="${KUBE_VERSIONS:-1.35.8 1.36.8}" # the one we run, and the next
cache="$(cd "$(dirname "$0")/../.." && pwd)/build/.kubeconform-cache"; mkdir -p "$cache"
files=(); while IFS= read -r f; do files+=("$f"); done < <(find "$@" -type f -name '*.yaml')
[ "${#files[@]}" -gt 0 ] || { echo "error: no manifests in $*" >&2; exit 1; }
# Kubernetes' own groups have no dot, or end in .k8s.io. The Gateway API and external-dns do too, but are installed separately.
custom="$(yq -N 'select(.kind and .apiVersion) | .apiVersion + "/" + .kind' "${files[@]}" | sort -u \
  | awk -F/ 'NF == 3 && $1 ~ /\./ && ($1 !~ /\.k8s\.io$/ || $1 ~ /^(gateway\.networking|externaldns)\.k8s\.io$/)' | paste -sd, -)"
for v in $versions; do
  kubeconform -strict -summary -skip "$custom" -cache "$cache" -kubernetes-version "$v" "${files[@]}" || { echo "error: not valid on Kubernetes $v (above)" >&2; exit 1; }
done
