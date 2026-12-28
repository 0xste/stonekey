#!/usr/bin/env bash
# Build the platform XRDs and Compositions as a Crossplane Configuration package (.xpkg). Offline.
#
#   configuration-build.sh [out-dir]     (default: build/configuration)
#
# The package holds the XRDs (tenant/apis/<api>/definition.yaml, the tenant contract) and their
# Compositions (platform/hub/crossplane/xrds/<api>/composition*.yaml), side by side as xrds/<api>/.
#
# The cluster does not install this package. Argo CD applies the same files on the hub as plain
# manifests (publish-platform.sh puts them in gitops/platform/hub/crossplane/xrds/), because Crossplane's package manager can't pull from the sandbox's plain-HTTP
# registry (see "Configuration package" in platform/hub/crossplane/tests/README.md). This script keeps the
# packaging path tested, so moving to a Configuration later (on a TLS registry such as
# Artifactory/ECR) is a one-line change in Argo.
#
# crossplane.yaml is generated, not checked in: its dependsOn list comes from the pinned
# Provider/Function objects in platform/hub/crossplane/packages/packages.yaml, so the two can't drift.
# Keeping it out of the repo also keeps it out of the GitOps tree, where Argo CD (directory.recurse)
# would try to apply a meta.pkg.crossplane.io object, which isn't a cluster API.
set -euo pipefail

infra="$(cd "$(dirname "$0")/../../.." && pwd)"
out="${1:-$infra/build/configuration}"
root="$out/package"
packages="$infra/platform/hub/crossplane/packages/packages.yaml"

xp() {
  if command -v crossplane >/dev/null 2>&1; then crossplane "$@"; else mise -C "$infra" exec -- crossplane "$@"; fi
}

# Minimum Crossplane version: the chart version Argo CD installs.
xp_version="v$(yq '.spec.sources[0].targetRevision' "$infra/platform/hub/addons/crossplane.yaml")"
[ "$xp_version" != "vnull" ] || { echo "error: no Crossplane version in platform/hub/addons/crossplane.yaml" >&2; exit 1; }

rm -rf "$out" && mkdir -p "$root"

# Every exact pin becomes an exact dependsOn constraint.
V="$xp_version" yq -n '
  {"apiVersion": "meta.pkg.crossplane.io/v1",
   "kind": "Configuration",
   "metadata": {
     "name": "stonekey-platform",
     "annotations": {
       "meta.crossplane.io/maintainer": "Stonekey platform",
       "meta.crossplane.io/description": "Stonekey platform APIs (SK-4 Bucket)"}},
   "spec": {
     "crossplane": {"version": ">=" + strenv(V)},
     "dependsOn": [load("'"$packages"'") | .[] | select(.kind == "Provider" or .kind == "Function") |
       {"apiVersion": .apiVersion, "kind": .kind,
        "package": (.spec.package | sub(":[^:/]+$", "")),
        "version": (.spec.package | sub("^.*:", ""))}]}}' >"$root/crossplane.yaml"

# Only XRDs and Compositions may sit next to crossplane.yaml. Every API needs both halves.
for d in "$infra"/tenant/apis/*/; do
  api="$(basename "$d")" comps="$infra/platform/hub/crossplane/xrds/$(basename "$d")"
  compgen -G "$comps/composition*.yaml" >/dev/null || { echo "error: tenant/apis/$api has no compositions in ${comps#"$infra/"}/" >&2; exit 1; }
  mkdir -p "$root/xrds/$api"
  cp "$d"definition.yaml "$comps"/composition*.yaml "$root/xrds/$api/"
done
for d in "$infra"/platform/hub/crossplane/xrds/*/; do
  [ -f "$infra/tenant/apis/$(basename "$d")/definition.yaml" ] ||
    { echo "error: ${d#"$infra/"} has compositions but no XRD in tenant/apis/$(basename "$d")/" >&2; exit 1; }
done

# --examples-root defaults to ./examples relative to the cwd; point it at an empty path so the package
# carries no examples (tenant claims live in tenant/example-service and are rendered per cluster).
xp xpkg build --package-root="$root" --examples-root="$root/examples" --package-file="$out/stonekey-platform.xpkg"
echo "built $out/stonekey-platform.xpkg (crossplane >= $xp_version)"
yq '.spec.dependsOn[] | "  dependsOn " + .kind + " " + .package + "@" + .version' "$root/crossplane.yaml"
