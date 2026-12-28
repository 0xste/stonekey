#!/usr/bin/env bash
# Check a service without deploying it: the checks the platform runs before anything reaches the GitOps
# repo (docs/platform/tenant-delivery.md). Writes nothing. Tenants can run it too, but the platform never
# trusts their result.
#
#   validate.sh <service-dir>
#
# Requires: helm, yq (v4), gitleaks, kubeconform (downloads the Kubernetes schemas once, into build/)
set -euo pipefail
shopt -s nullglob

infra="$(cd "$(dirname "$0")/../.." && pwd)"
svc="$(cd "${1:?usage: $0 <service-dir>}" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
die() { echo "error: $*" >&2; exit 1; }

# Input: small, regular .yaml files only. Everything after this works on a copy of exactly those.
[ -e "$svc/catalog-info.yaml" ] && [ -e "$svc/deploy" ] || die "catalog-info.yaml and deploy/ are required"
bad="$(cd "$svc" && find catalog-info.yaml deploy ! -type d \( ! -type f -o ! -name '*.yaml' -o -size +64k \))"
[ -z "$bad" ] || die "only regular .yaml files up to 64 KB are allowed: $(printf %q "$bad")"
[ -n "$(find "$svc/deploy" -type f)" ] || die "deploy/ is empty; removing a service is a request to the platform"
mkdir "$work/svc" && cp -R "$svc/catalog-info.yaml" "$svc/deploy" "$work/svc/"

# Secrets: the platform's config, and no exceptions made by the tenant.
(cd "$work" && gitleaks dir svc --config "$infra/.gitleaks.toml" --ignore-gitleaks-allow --redact --verbose --no-banner) \
  || die "secret found in the values or claims (above); remove it and replace the credential"

# Render: placement, chart rules, values schema and allowed claim kinds.
GITOPS_MODE=monorepo GITOPS_DIR="$work/out" "$infra/platform/render/stonekey-render.sh" "$work/svc"

# Claim schemas, from the APIs themselves. Unknown fields fail; the renderer adds spec.crossplane.
mkdir "$work/schemas"
for api in "$infra"/tenant/apis/*/definition.yaml; do
  kind="$(yq '.spec.names.kind | downcase' "$api")"
  for v in $(yq '.spec.versions[] | select(.served) | .name' "$api"); do
    V="$v" yq -o=json '.spec.versions[] | select(.name == strenv(V)) | .schema.openAPIV3Schema
      | (.properties.spec | .. | select(tag == "!!map" and .type == "object" and has("properties"))).additionalProperties = false
      | .properties.spec.properties.crossplane = {}' "$api" >"$work/schemas/${kind}_$v.json"
  done
done

# Output: schema-valid, and only in the tenant's own namespace.
ns="$(yq 'select(.kind == "Component") | .metadata.annotations."stonekey.xyz/namespace"' "$work/svc/catalog-info.yaml")"
workloads=("$work"/out/clusters/*/*/*/*/"$ns"/*/workload.yaml)
claims=("$work"/out/clusters/*/*/*/*/"$ns"/*/claims/*.yaml)
other="$(NS="$ns" yq -N 'select(. != null and .metadata.namespace != strenv(NS)) | .kind + " in namespace " + (.metadata.namespace // "(none)")' \
  "${workloads[@]}" "${claims[@]}" | sort -u)"
[ -z "$other" ] || die "objects outside namespace $ns: $other"
# Skipped kinds have no published schema. The cache keeps a failed download from failing the check.
cache="$infra/build/.kubeconform-cache"; mkdir -p "$cache"
kubeconform -strict -summary -skip HTTPRoute,DNSEndpoint -cache "$cache" -kubernetes-version 1.35.0 "${workloads[@]}" \
  || die "the rendered manifests failed the Kubernetes schema check (above)"
[ "${#claims[@]}" -eq 0 ] || kubeconform -summary -schema-location "$work/schemas/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" "${claims[@]}" \
  || die "a claim doesn't match its API (above)"
echo "valid: nothing was deployed"
