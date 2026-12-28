#!/usr/bin/env bash
# Publish the platform layer into the GitOps repo and commit it as stonekey-bot.
# (Argo CD on the hub picks it up from the commit and syncs the hub and every workload cluster.)
#
#   publish-platform.sh                          publish and commit
#   publish-platform.sh --environments <dir>     only write the per-cluster identity files for EVERY
#                                                workload cluster in the inventory (any provider) into
#                                                <dir>, no commit (platform/hub/crossplane/tests/crossplane-check.sh)
#   NO_COMMIT=1 publish-platform.sh              write gitops/platform/ but don't init or commit (tests)
#
# The hub's desired state lives in three places in this repo; publish assembles it into one tree,
# copying only Kubernetes manifests (*.yaml), never tests, scripts or READMEs. That tree is what the
# root apps in platform/bootstrap/root-apps.yaml point at:
#
#   gitops/platform/hub/                    -> Application platform-mgmt (the hub)
#     crossplane/, addons/                  <- platform/hub/**/*.yaml, except platform/hub/crossplane/tests/
#     crossplane/xrds/<api>/definition.yaml <- tenant/apis/<api>/*.yaml (the XRDs, next to their compositions)
#     emulators/<name>/                     <- local/emulators/<name>/*.yaml (AWS Emulator image pinned)
#     environments/<cluster>.yaml           <- per kind workload cluster, from the inventory:
#       EnvironmentConfig <cluster>         identity for compositions (below)
#       ClusterProviderConfig <cluster>     provider-kubernetes credentials for delivering outputs into that
#                                           cluster (Secret kubeconfig-<cluster>, from local/scripts/register-cluster.sh)
#   gitops/platform/workload/               -> ApplicationSet platform-workload (every workload cluster)
#                                           <- platform/workload/**/*.yaml
#
# EnvironmentConfig data (the contract with platform/hub/crossplane/xrds/bucket/composition-*.yaml):
#   cluster, env, region (logical), provider, providerRegion (platform/inventory/regions.yaml),
#   storage                s3 | gcs | s3-compatible (inventory; default by provider)
#   storageEndpoint        what WORKLOAD pods use to reach storage; kind only:
#                            s3            AWS Emulator on the hub
#                            s3-compatible the S3-compatible server on the hub
#   storageProviderConfig  ClusterProviderConfig the storage MRs use (platform/hub/crossplane/config):
#                            s3 -> default, s3-compatible -> s3-compatible, gcs -> gcp
#   providerConfig         provider-kubernetes ClusterProviderConfig, = <cluster>
set -euo pipefail
shopt -s nullglob
infra="$(cd "$(dirname "$0")/../.." && pwd)"
INVENTORY="${INVENTORY:-$infra/platform/inventory/clusters.yaml}"
REGIONS="${REGIONS:-$infra/platform/inventory/regions.yaml}"
GITOPS_DIR="${GITOPS_DIR:-$infra/build/gitops}"
REGISTRY="${REGISTRY:-localhost:5050}"
# Each URL works on the hub (the server's own Service) and on workload clusters (a selectorless
# Service to the hub's NodePort, written by register-cluster.sh), so compositions hand it to workloads as is.
AWS_EMULATOR_ENDPOINT="http://aws-emulator.aws-emulator.svc.cluster.local:4566"
S3_COMPATIBLE_ENDPOINT="http://s3-compatible.s3-compatible.svc.cluster.local:3900"
S3_COMPATIBLE_MANIFEST="$infra/local/emulators/s3-compatible/s3-compatible.yaml"

die() { echo "error: $*" >&2; exit 1; }

# <cluster> -> "<provider> <env> <region> <storage>" (storage defaulted by provider, as the renderer does)
cluster_row() {
  C="$1" yq -o=tsv '.clusters[] | select(.cluster == strenv(C) and (.role // "workload") == "workload")
    | [.provider, .env, .region,
       (.storage // ({"eks": "s3", "gke": "gcs", "rke2": "s3-compatible"}[.provider]) // "s3")]' "$INVENTORY"
}

# The S3-compatible server serves exactly one region (s3_region in its config).
s3_compatible_region() {
  yq 'select(.kind == "ConfigMap") | .data."garage.toml"' "$S3_COMPATIBLE_MANIFEST" |
    awk -F'"' '/^[[:space:]]*s3_region[[:space:]]*=/ { print $2 }'
}

environment_yaml() { # <cluster>
  local cluster="$1" provider env region storage preg endpoint="" spc
  IFS=$'\t' read -r provider env region storage <<<"$(cluster_row "$cluster")"
  [ -n "$env" ] || die "$cluster is not a workload cluster in $INVENTORY"
  preg="$(R="$region" P="$provider" yq '.regions[strenv(R)].providers[strenv(P)] // ""' "$REGIONS")"
  [ -n "$preg" ] || die "$cluster: no $provider mapping for region '$region' in $REGIONS"
  case "$storage" in
    s3)            spc=default ;;
    s3-compatible) spc=s3-compatible ;;
    gcs)           spc=gcp ;;
    *) die "$cluster: unknown storage '$storage' (want s3, gcs or s3-compatible)" ;;
  esac
  if [ "$provider" = kind ]; then
    case "$storage" in
      s3) endpoint="$AWS_EMULATOR_ENDPOINT" ;;
      s3-compatible)
        endpoint="$S3_COMPATIBLE_ENDPOINT"
        # Garage rejects any other signing region or LocationConstraint, so this must hold.
        [ "$preg" = "$s3_compatible_region" ] ||
          die "$cluster: providerRegion $preg != the S3-compatible server's region $s3_compatible_region ($S3_COMPATIBLE_MANIFEST)" ;;
      *) die "$cluster: kind clusters support storage s3 or s3-compatible, not $storage" ;;
    esac
  fi
  cat <<YAML
# Generated by publish-platform.sh from platform/inventory/clusters.yaml and platform/inventory/regions.yaml.
# Synced to the hub (platform-mgmt).
apiVersion: apiextensions.crossplane.io/v1beta1
kind: EnvironmentConfig
metadata:
  name: $cluster
  labels:
    stonekey.xyz/cluster: $cluster
  annotations:
    argocd.argoproj.io/sync-wave: "1"
data:
  cluster: $cluster
  env: $env
  region: $region
  provider: $provider
  providerRegion: $preg
  storage: $storage
YAML
  [ -z "$endpoint" ] || echo "  storageEndpoint: \"$endpoint\""
  cat <<YAML
  storageProviderConfig: $spc
  providerConfig: $cluster
---
# provider-kubernetes target for $cluster.$([ "$provider" = kind ] && echo " LOCAL ONLY: the kubeconfig is KIND's cluster-admin.")
apiVersion: kubernetes.m.crossplane.io/v1alpha1
kind: ClusterProviderConfig
metadata:
  name: $cluster
  annotations:
    argocd.argoproj.io/sync-wave: "1"
spec:
  credentials:
    source: Secret
    secretRef:
      namespace: crossplane-system
      name: kubeconfig-$cluster
      key: kubeconfig
YAML
}

s3_compatible_region="$(s3_compatible_region)"
[ -n "$s3_compatible_region" ] || die "no s3_region in $S3_COMPATIBLE_MANIFEST"
workload_clusters() { # [provider]
  P="${1:-}" yq '.clusters[] | select((.role // "workload") == "workload" and (strenv(P) == "" or .provider == strenv(P))) | .cluster' "$INVENTORY"
}

if [ "${1:-}" = "--environments" ]; then
  dir="${2:?usage: publish-platform.sh --environments <dir>}"
  mkdir -p "$dir"
  for c in $(workload_clusters); do environment_yaml "$c" >"$dir/$c.yaml"; done
  exit 0
fi

# shellcheck source=gitops-init.sh
. "$infra/local/scripts/gitops-init.sh"
if [ -n "${NO_COMMIT:-}" ]; then mkdir -p "$GITOPS_DIR"
else [ -d "$GITOPS_DIR/.git" ] || GITOPS_DIR="$GITOPS_DIR" init >/dev/null; fi

# Locked emulator image (local/images/aws-emulator/VERSION.lock, from local/scripts/emulator-image.sh).
tag="$(awk -F': ' '$1 == "tag" { print $2 }' "$infra/local/images/aws-emulator/VERSION.lock" 2>/dev/null || true)"
[ -n "$tag" ] || die "local/images/aws-emulator/VERSION.lock missing, so run 'make emulator-image' first"

# Build the whole tree in a scratch dir first, so an inventory or manifest error fails before the
# GitOps repo is touched (Argo prunes: a half-written platform/hub would delete hub objects).
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
stage="$tmp/platform"
kind_clusters="$(workload_clusters kind)"
mkdir -p "$tmp/envs"
for c in $kind_clusters; do environment_yaml "$c" >"$tmp/envs/$c.yaml"; done

# Copy the manifests under <src> into <dst>, keeping relative paths. Argo CD would also read .yml
# and .json, so refuse those rather than drop them silently. Extra find args exclude paths.
copy_manifests() { # <src> <dst> [find predicates]
  local src="$1" dst="$2" f rel; shift 2
  f="$(find "$src" \( -name '*.yml' -o -name '*.json' \) "$@" -print | head -1)"
  [ -z "$f" ] || die "${f#"$infra/"}: use .yaml (publish copies only *.yaml)"
  while IFS= read -r f; do
    rel="${f#"$src/"}"; mkdir -p "$dst/$(dirname "$rel")"; cp "$f" "$dst/$rel"
  done < <(find "$src" -type f -name '*.yaml' "$@" -print)
}

copy_manifests "$infra/platform/hub" "$stage/hub" -not -path "$infra/platform/hub/crossplane/tests/*"
# XRDs (the tenant contract) go next to their compositions; each API needs both.
for api in "$infra"/tenant/apis/*/; do
  api="$(basename "$api")"
  compgen -G "$infra/platform/hub/crossplane/xrds/$api/composition*.yaml" >/dev/null ||
    die "tenant/apis/$api has no compositions in platform/hub/crossplane/xrds/$api/"
  copy_manifests "$infra/tenant/apis/$api" "$stage/hub/crossplane/xrds/$api"
done
for d in "$infra"/platform/hub/crossplane/xrds/*/; do
  [ -d "$infra/tenant/apis/$(basename "$d")" ] ||
    die "platform/hub/crossplane/xrds/$(basename "$d") has compositions but no XRD in tenant/apis/$(basename "$d")/"
done
# Local stand-ins for cloud storage, run on the hub (harness only; real hubs use the cloud).
for d in "$infra"/local/emulators/*/; do copy_manifests "${d%/}" "$stage/hub/emulators/$(basename "$d")"; done
copy_manifests "$infra/platform/workload" "$stage/workload"

{ grep -rl '\${AWS_EMULATOR_IMAGE}' "$stage" || true; } | while read -r f; do
  sed -i.bak "s#\${AWS_EMULATOR_IMAGE}#$REGISTRY/stonekey/aws-emulator:$tag#g" "$f" && rm -f "$f.bak"
done

# Everything Argo will apply must be a cluster object: no leftover placeholders, no fixtures or
# package metadata (meta.pkg.crossplane.io, which is not a cluster API).
while IFS= read -r f; do
  rel="${f#"$stage/"}"
  bad="$(yq -N 'select(. != null and (.apiVersion == null or .kind == null)) | "document " + (document_index | tostring) + " has no apiVersion/kind"' "$f")" ||
    die "platform/$rel: not valid YAML"
  [ -z "$bad" ] || die "platform/$rel: $bad"
  bad="$(yq -N 'select(.apiVersion // "" | test("^meta\\.pkg\\.crossplane\\.io/")) | .kind' "$f")"
  [ -z "$bad" ] || die "platform/$rel: package metadata ($bad) is not a cluster object"
  bad="$(yq -N '.. | select(tag == "!!str" and test("\\$\\{[A-Z_]+\\}")) ' "$f" | head -1)"
  [ -z "$bad" ] || die "platform/$rel: unsubstituted placeholder: $bad"
done < <(find "$stage" -type f -name '*.yaml')

envdir="$stage/hub/environments"
mkdir -p "$envdir"
for c in $kind_clusters; do cp "$tmp/envs/$c.yaml" "$envdir/$c.yaml"; done

# Chart values for the Argo CD and Crossplane Applications (platform/hub/addons). Copied after the
# checks above: values files aren't cluster objects. Site extras (.local/local.mk) become one more
# file, or Argo CD would revert them.
mkdir -p "$stage/values"
cp "$infra"/local/values/*.yaml "$stage/values/"
for pair in "argocd:${ARGOCD_EXTRA_VALUES:-}" "crossplane:${CROSSPLANE_EXTRA_VALUES:-}"; do
  files="${pair#*:}"
  [ -n "$files" ] || continue
  # Later files win, as with repeated `helm -f`.
  # shellcheck disable=SC2086
  yq ea '. as $f ireduce ({}; . * $f)' $files >"$stage/values/${pair%%:*}-site.yaml" ||
    die "cannot merge extra values: $files"
done

rm -rf "$GITOPS_DIR/platform"
mv "$stage" "$GITOPS_DIR/platform"

for c in $kind_clusters; do
  IFS=$'\t' read -r _ env region _ <<<"$(cluster_row "$c")"
  # cluster-config syncs this folder to the cluster; it must exist before any tenant is rendered.
  d="$GITOPS_DIR/clusters/kind/$env/$region/$c/_cluster"; mkdir -p "$d"
  [ -e "$d/README.md" ] || printf '# %s\n\nPlatform state for %s, synced by ApplicationSet cluster-config on the hub.\nWritten by stonekey-render.sh (tenants/). Do not edit by hand.\n' "$c" "$c" >"$d/README.md"
done

# hub-tenancy syncs this folder to the hub; it must exist before the first tenant render.
hubdir="$GITOPS_DIR/clusters/kind/_hub"; mkdir -p "$hubdir"
[ -e "$hubdir/README.md" ] || printf '# _hub\n\nTenant Namespaces and AppProjects on the hub, synced by Application hub-tenancy.\nWritten by stonekey-render.sh. Do not edit by hand.\n' >"$hubdir/README.md"

[ -n "${NO_COMMIT:-}" ] || commit_as_bot "$GITOPS_DIR" "publish platform (aws-emulator $tag)"
