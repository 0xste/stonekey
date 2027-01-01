#!/usr/bin/env bash
# Check a service without deploying it: the checks the platform runs before anything reaches the GitOps
# repo (docs/platform/tenant-delivery.md). Writes nothing. Tenants can run it too, but the platform never
# trusts their result.
#
#   validate.sh <repo>/.stonekey/<service>
#
# Requires: helm, yq (v4), gitleaks, kubeconform (downloads the Kubernetes schemas once, into build/)
set -euo pipefail
shopt -s nullglob

infra="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=shared.sh
. "$infra/platform/render/shared.sh" # claim_schemas
svc="$(cd "${1:?usage: $0 <repo>/.stonekey/<service>}" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
die() { echo "error: $*" >&2; exit 1; }
[ ! -L "${1%/}" ] || die "$1 can't be a symlink"
[ "$(basename "$(dirname "$svc")")" = .stonekey ] || die "$1: a service is a folder in .stonekey/"

# Input: small, regular .yaml files only. Everything after this works on a copy of exactly those.
bad="$(cd "$svc" && find . ! -type d \( ! -type f -o ! -name '*.yaml' -o -size +64k \))"
[ -z "$bad" ] || die "only regular .yaml files up to 64 KB are allowed: $(printf %q "$bad")"
[ -n "$(find "$svc" -type f)" ] || die "$(basename "$svc")/ is empty; removing a service is a request to the platform"
export REPOSITORY="${REPOSITORY:-$(origin_of "$svc")}"
mkdir -p "$work/repo/.stonekey" && cp -R "$svc" "$work/repo/.stonekey/"

# Secrets: the platform's config, and no exceptions made by the tenant.
(cd "$work" && gitleaks dir repo --config "$infra/.gitleaks.toml" --ignore-gitleaks-allow --redact --verbose --no-banner) \
  || die "secret found in the values or claims (above); remove it and replace the credential"

# Render: placement, chart rules, values schema and allowed claim kinds.
GITOPS_MODE=monorepo GITOPS_DIR="$work/out" "$infra/platform/render/stonekey-render.sh" "$work/repo/.stonekey/$(basename "$svc")"

# Claim schemas, from the APIs themselves. Unknown fields fail; the renderer adds spec.crossplane.
claim_schemas "$work/schemas"

# Output: schema-valid, and only in the tenant's own namespace.
tenancy=("$work"/out/clusters/_hub/*/tenants/*/_tenant.yaml)
ns="$(basename "$(dirname "${tenancy[0]}")")"
workloads=("$work"/out/clusters/*/*/*/*/*/*/*/workload.yaml)
claims=("$work"/out/clusters/*/*/*/*/*/*/*/claims/*.yaml)
other="$(NS="$ns" yq -N 'select(. != null and .metadata.namespace != strenv(NS)) | .kind + " in namespace " + (.metadata.namespace // "(none)")' \
  "${workloads[@]}" ${claims[@]+"${claims[@]}"} | sort -u)"   # macOS has bash 3.2: there an empty list is an unset one
[ -z "$other" ] || die "objects outside namespace $ns: $other"
# The clusters refuse an image by tag only, and then nothing starts.
bad="$(yq -N '.. | select(tag == "!!map" and has("image")) | .image | select(tag == "!!str")' "${workloads[@]}" | grep -vE '@sha256:[a-f0-9]{64}$' | sort -u | paste -sd' ' - || true)"
[ -z "$bad" ] || die "needs a digest (image.digest, from the summary of your build): $bad"
# Skipped kinds have no published schema. The cache keeps a failed download from failing the check.
cache="$infra/build/.kubeconform-cache"; mkdir -p "$cache"
kubeconform -strict -summary -skip HTTPRoute,DNSEndpoint -cache "$cache" -kubernetes-version 1.35.8 "${workloads[@]}" \
  || die "the rendered manifests failed the Kubernetes schema check (above)"
[ "${#claims[@]}" -eq 0 ] || kubeconform -summary -schema-location "$work/schemas/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" "${claims[@]}" \
  || die "a claim doesn't match its API (above)"
echo "valid: nothing was deployed"
