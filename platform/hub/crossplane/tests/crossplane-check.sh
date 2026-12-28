#!/usr/bin/env bash
# Offline test suite for the Crossplane layer. No cluster and no kubectl. Function containers
# and the Crossplane render engine run on the local Docker API (Podman works too).
#
#   platform/hub/crossplane/tests/crossplane-check.sh            (make test-crossplane)
#
# Crossplane runs on the hub (management cluster) and holds the XRs of every workload cluster.
#
# Steps:
#   1. validate the platform manifests (packages, provider configs, XRD, composition, the
#      generated per-cluster EnvironmentConfigs) against the Crossplane and pinned
#      provider/function schemas (XRD from tenant/apis, compositions from platform/hub/crossplane/xrds);
#      the hub tree publish-platform.sh assembles holds the XRD, compositions and emulators, no fixtures
#   2. render the fixture claims in platform/hub/crossplane/tests/xrs (turned into hub XRs the way
#      stonekey-render.sh does) for every kind workload cluster and one real cluster per
#      (provider, storage), plus the real tenant claims the renderer produces for
#      tenant/example-service right now for EVERY workload cluster (into a scratch GitOps dir,
#      never the real one). Each XR is rendered with the Composition its compositionSelector
#      picks (bucket-s3, bucket-s3-compatible or bucket-gcs, by the cluster's storage), against ALL
#      EnvironmentConfigs at once (as on a hub, so the cluster-label selection is exercised), then
#      every composed resource is asserted and validated
#   3. cross-checks: no two different (env, region, namespace, logical name) share a physical
#      name; no two hub objects of one kind share a namespace/name; known names stay stable and
#      are the same under every Composition
#   4. negative cases: platform/hub/crossplane/tests/invalid must fail validation; a broken EnvironmentConfig,
#      an XR whose cluster has no EnvironmentConfig, an XR without the logical-name label, and an
#      XR whose Composition doesn't match its cluster's storage must fail rendering
#   5. build the optional Configuration package (platform/hub/crossplane/configuration-build.sh)
#
# Env: DOCKER_HOST (default unix:///var/run/docker.sock), RENDER_ENGINE=podman|docker
# (default podman when the podman CLI exists, see platform/hub/crossplane/tests/bin/podman-render-engine.sh).
# Output lands in build/crossplane-check/. Exits non-zero on any failure.
set -euo pipefail
shopt -s nullglob

infra="$(cd "$(dirname "$0")/../../../.." && pwd)"
tests="$infra/platform/hub/crossplane/tests"
out="$infra/build/crossplane-check"
cache="$infra/build/.crossplane-cache"
platform="$infra/platform/hub/crossplane"
xrd="$infra/tenant/apis/bucket/definition.yaml" # the Bucket XRD (tenant contract); compositions in $platform/xrds/bucket
inventory="$infra/platform/inventory/clusters.yaml"
tenant_repo="$infra/tenant/example-service"
GROUP_VERSION="platform.stonekey.xyz/v1alpha1"
T=tests.stonekey.xyz # fixture annotation prefix

rm -rf "$out" && mkdir -p "$out/renders" "$out/envs"

# --- tooling -----------------------------------------------------------------------------------
export DOCKER_HOST="${DOCKER_HOST:-unix:///var/run/docker.sock}"
if command -v crossplane >/dev/null 2>&1; then XP="$(command -v crossplane)"; else XP="$(mise -C "$infra" which crossplane)"; fi
grep -q 'version v4' <<<"$(yq --version 2>/dev/null)" || { echo "error: yq v4 required" >&2; exit 2; }
if command -v sha256sum >/dev/null 2>&1; then sha256() { sha256sum | cut -c1-64; }; else sha256() { shasum -a 256 | cut -c1-64; }; fi

# Render and validate with the same Crossplane version the cluster runs (platform/hub/addons/crossplane.yaml).
XP_VERSION="v$(yq '.spec.sources[0].targetRevision' "$infra/platform/hub/addons/crossplane.yaml")"
[ "$XP_VERSION" != "vnull" ] || { echo "error: no Crossplane version in platform/hub/addons/crossplane.yaml" >&2; exit 2; }
export CROSSPLANE_RENDER_IMAGE="xpkg.crossplane.io/crossplane/crossplane:$XP_VERSION"
engine="${RENDER_ENGINE:-$(command -v podman >/dev/null 2>&1 && echo podman || echo docker)}"
case "$engine" in
  podman) engine_flags=(--crossplane-binary="$tests/bin/podman-render-engine.sh") ;;
  docker) engine_flags=(--crossplane-version="$XP_VERSION") ;;
  *) echo "error: RENDER_ENGINE must be podman or docker" >&2; exit 2 ;;
esac
validate_flags=(--cache-dir="$cache" --crossplane-image="$CROSSPLANE_RENDER_IMAGE" --error-on-missing-schemas --skip-success-results)
echo "crossplane CLI $("$XP" version --client 2>/dev/null | awk '{print $NF}'), engine $engine ($CROSSPLANE_RENDER_IMAGE)"

# --- reporting ---------------------------------------------------------------------------------
pass=0; failed=()
errs=()
err() { errs+=("$*"); }
finish_case() { # <label> [detail file to show on failure]
  if [ "${#errs[@]}" -eq 0 ]; then
    pass=$((pass + 1)); echo "  ok    $1"
  else
    failed+=("$1"); echo "  FAIL  $1"
    printf '          - %s\n' "${errs[@]}"
    if [ -n "${2:-}" ] && [ -s "$2" ]; then sed 's/^/          | /' "$2" | head -40; fi
  fi
  errs=()
}
eq() { [ "$2" = "$3" ] || err "$1: got '$2', want '$3'"; }

# --- inputs derived from the repo ---------------------------------------------------------------
yq 'select(.kind == "Function")' "$platform/packages/packages.yaml" >"$out/functions.yaml"
# Schemas: the pinned Providers (plus their family providers, which own ClusterProviderConfig),
# the Functions (their Input schemas) and the XRDs.
{
  yq 'select(.kind == "Provider" or .kind == "Function")' "$platform/packages/packages.yaml"
  for fam in aws gcp; do
    echo "---"
    F="$fam" yq 'select(.kind == "Provider" and (.spec.package | test("/provider-" + strenv(F) + "-")))
        | .metadata.name = "provider-family-" + strenv(F)
        | .spec.package |= sub("/provider-[a-z]+-[a-z0-9]+:", "/provider-family-" + strenv(F) + ":")' \
      "$platform/packages/packages.yaml" | yq 'select(di == 0)'
  done
  for d in "$infra"/tenant/apis/*/definition.yaml; do echo "---"; cat "$d"; done
} >"$out/extensions.yaml"

# Per-cluster identity, written by publish-platform.sh itself (one per workload cluster, every
# provider): EnvironmentConfig <cluster> (label stonekey.xyz/cluster) + provider-kubernetes
# ClusterProviderConfig <cluster>. See publish-platform.sh for the data keys.
"$infra/platform/render/publish-platform.sh" --environments "$out/envs-full" >"$out/environments.log" 2>&1 ||
  { echo "error: publish-platform.sh --environments failed (see ${out#"$infra/"}/environments.log)" >&2; cat "$out/environments.log" >&2; exit 1; }
for f in "$out"/envs-full/*.yaml; do yq 'select(.kind == "EnvironmentConfig")' "$f" >"$out/envs/$(basename "$f")"; done
# shellcheck disable=SC2207 # cluster names have no spaces; mapfile needs bash 4
clusters=($(yq '.clusters[] | select((.role // "workload") == "workload") | .cluster' "$inventory"))
envdata() { yq ".data.$2 // \"\"" "$out/envs/$1.yaml"; } # <cluster> <key>
# Fixtures render for every kind cluster and the first real cluster of each (provider, storage).
fixture_clusters=() seen=" "
for c in "${clusters[@]}"; do
  k="$(envdata "$c" provider)/$(envdata "$c" storage)"
  if [ "$(envdata "$c" provider)" = kind ] || [[ "$seen" != *" $k "* ]]; then fixture_clusters+=("$c"); seen+="$k "; fi
done
# Everything a hub could hold, so the composition's label selector has to pick the right one.
all_envs="$out/all-envs.yaml"
for e in "$out"/envs/*.yaml; do echo "---"; cat "$e"; done >"$all_envs"

# A tenant claim as stonekey-render.sh puts it on the hub (name, labels, composition selector;
# tenant labels overwritten). <storage> defaults to the cluster's.
hubify() { # <claim file> <cluster> <out file> [storage]
  C="$2" P="$(envdata "$2" provider)" S="${4:-$(envdata "$2" storage)}" yq '
    .metadata.labels."stonekey.xyz/logical-name" = .metadata.name
    | .metadata.labels."stonekey.xyz/cluster" = strenv(C)
    | .metadata.labels."stonekey.xyz/tenant" = .metadata.namespace
    | .metadata.labels."stonekey.xyz/provider" = strenv(P)
    | .metadata.labels."stonekey.xyz/storage" = strenv(S)
    | .spec.crossplane.compositionSelector.matchLabels = {"stonekey.xyz/storage": strenv(S)}
    | .metadata.name = strenv(C) + "--" + .metadata.name' "$1" >"$3"
}

# What Crossplane does with spec.crossplane.compositionSelector: the Composition whose labels
# contain every selector label. Exactly one must match; no selector means the XRD default.
select_composition() { # <xr file> -> composition file
  local sel f matches=()
  sel="$(yq '.spec.crossplane.compositionSelector.matchLabels // {} | to_entries | map(.key + "=" + .value) | join(",")' "$1")"
  if [ -z "$sel" ]; then
    sel="$(yq '.spec.defaultCompositionRef.name' "$xrd")"
    for f in "$platform"/xrds/bucket/composition-*.yaml; do [ "$(yq '.metadata.name' "$f")" = "$sel" ] && matches+=("$f"); done
  else
    for f in "$platform"/xrds/bucket/composition-*.yaml; do
      [ "$(S="$sel" yq '(strenv(S) | split(",")) - (.metadata.labels // {} | to_entries | map(.key + "=" + .value)) | length' "$f")" = 0 ] &&
        matches+=("$f")
    done
  fi
  [ "${#matches[@]}" = 1 ] || { echo "selector '$sel' matches ${#matches[@]} compositions" >&2; return 1; }
  echo "${matches[0]}"
}

# The real tenant's claims for every provider, rendered now into a scratch GitOps dir (never the live one).
scratch="$out/gitops"
if [ -f "$tenant_repo/catalog-info.yaml" ]; then
  GITOPS_DIR="$scratch" NO_COMMIT=1 "$infra/platform/render/stonekey-render.sh" "$tenant_repo" >"$out/tenant-render.log" 2>&1 ||
    { echo "error: stonekey-render.sh failed for $tenant_repo (see ${out#"$infra/"}/tenant-render.log)" >&2; exit 1; }
fi

# The physical-name convention, written independently of the compositions (see composition-s3.yaml).
physical_name() { # <env> <logical region> <namespace> <name>
  local p h
  p="$(printf '%s-%s' "$3" "$4" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9-]+/-/g; s/-{2,}/-/g; s/google/ggl/g')"
  if [[ "$p" =~ ^(xn--|sthree|amzn-s3-demo-|goog) ]]; then p="sk-$p"; fi
  p="$(printf '%s' "${p:0:54}" | sed -E 's/-+$//')"
  h="$(printf '%s/%s/%s/%s' "$1" "$2" "$3" "$4" | sha256 | cut -c1-8)"
  printf '%s-%s' "$p" "$h"
}

# Rules a generated name must meet for S3 (https://docs.aws.amazon.com/AmazonS3/latest/userguide/bucketnamingrules.html)
# and GCS (https://cloud.google.com/storage/docs/buckets#naming), whatever the storage: the
# convention is shared.
check_bucket_name() { # <name>
  local n="$1"
  [ "${#n}" -ge 3 ] && [ "${#n}" -le 63 ] || err "physical name '$n' is ${#n} chars, want 3-63"
  [[ "$n" =~ ^[a-z0-9][a-z0-9-]*[a-z0-9]$ ]] || err "physical name '$n' must be [a-z0-9-], start and end with a letter or digit"
  [[ "$n" =~ ^(xn--|sthree|amzn-s3-demo-) ]] && err "physical name '$n' uses an S3-reserved prefix"
  [[ "$n" =~ (-s3alias|--ol-s3|--x-s3|--table-s3)$ ]] && err "physical name '$n' uses an S3-reserved suffix"
  [[ "$n" =~ ^goog ]] && err "physical name '$n' starts with goog (GCS-reserved)"
  [[ "$n" == *google* ]] && err "physical name '$n' contains google (GCS-reserved)"
  return 0
}
gcs_label_value() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9_-]/_/g' | cut -c1-63; }

# --- 1. platform manifests ----------------------------------------------------------------------
echo "== platform manifests"
manifests="$platform/packages/packages.yaml,$platform/config/provider-configs.yaml"
for d in "$infra"/tenant/apis/*/definition.yaml; do manifests+=",$d"; done
for f in "$platform"/xrds/*/composition-*.yaml; do manifests+=",$f"; done
for e in "$out"/envs-full/*.yaml; do manifests+=",$e"; done
if ! "$XP" resource validate "${validate_flags[@]}" "$out/extensions.yaml" "$manifests" >"$out/platform.validate" 2>&1; then
  err "crossplane resource validate failed"
fi
yq -e 'select(.kind == "Provider" and .metadata.name == "provider-kubernetes")' "$platform/packages/packages.yaml" >/dev/null 2>&1 ||
  err "provider-kubernetes is not pinned (it delivers ConfigMaps to workload clusters)"
for s in s3 s3-compatible gcs; do
  n="$(for f in "$platform"/xrds/bucket/composition-*.yaml; do S="$s" yq 'select(.metadata.labels."stonekey.xyz/storage" == strenv(S)) | .metadata.name' "$f"; done | wc -l | tr -d ' ')"
  [ "$n" = 1 ] || err "$n Compositions labelled stonekey.xyz/storage=$s, want exactly 1"
done
finish_case "validate packages, provider configs, XRD, compositions (one per storage), EnvironmentConfigs" "$out/platform.validate"

# What Argo CD applies on the hub is the tree publish-platform.sh assembles (gitops/platform/hub):
# it must carry the XRD, every composition and the emulators, and none of these test fixtures.
pub="$out/published"
NO_COMMIT=1 GITOPS_DIR="$pub" "$infra/platform/render/publish-platform.sh" >"$out/publish.log" 2>&1 || err "publish-platform.sh failed"
for f in crossplane/xrds/bucket/definition.yaml emulators/aws-emulator/aws-emulator.yaml emulators/s3-compatible/s3-compatible.yaml; do
  [ -f "$pub/platform/hub/$f" ] || err "published hub tree has no $f"
done
for f in "$platform"/xrds/bucket/composition-*.yaml; do
  [ -f "$pub/platform/hub/crossplane/xrds/bucket/$(basename "$f")" ] || err "published hub tree has no $(basename "$f")"
done
[ -z "$(find "$pub/platform" -path '*/tests/*' -o -type f ! -name '*.yaml' 2>/dev/null)" ] || err "published platform tree holds tests or non-manifests"
grep -rq 'AWS_EMULATOR_IMAGE' "$pub/platform" 2>/dev/null && err "AWS Emulator image not pinned in the published tree"
finish_case "published hub tree: XRD + compositions + emulators, manifests only" "$out/publish.log"

# --- 2. render + assert + validate --------------------------------------------------------------
render_case() { # <label> <hub xr file> <cluster>  (renders against every EnvironmentConfig)
  local label="$1" xr="$2" cluster="$3" envf="$out/envs/$3.yaml" id res comp
  id="$(echo "$label" | tr '/ ' '__')"; res="$out/renders/$id.yaml"

  # Inputs
  local ns name xrname env region preg storage endpoint spc retention want
  ns="$(yq '.metadata.namespace // ""' "$xr")"; xrname="$(yq '.metadata.name' "$xr")"
  name="$(yq '.metadata.labels."stonekey.xyz/logical-name" // ""' "$xr")"
  env="$(envdata "$cluster" env)"; region="$(envdata "$cluster" region)"; preg="$(envdata "$cluster" providerRegion)"
  storage="$(envdata "$cluster" storage)"; endpoint="$(envdata "$cluster" storageEndpoint)"; spc="$(envdata "$cluster" storageProviderConfig)"
  retention="$(yq '.spec.lifecycle.retentionDays // ""' "$xr")"
  want="$(yq ".metadata.annotations.\"$T/expect-bucket-name\" // \"\"" "$xr")"

  if ! comp="$(select_composition "$xr" 2>"$res.err")"; then
    err "composition selection failed"; finish_case "$label" "$res.err"; return
  fi
  eq "selected composition" "$(yq '.metadata.name' "$comp")" "bucket-$storage"

  local observed=() o
  o="$(yq ".metadata.annotations.\"$T/observed-resources\" // \"\"" "$xr")"
  if [ -n "$o" ]; then # observed MRs as they'd exist on the hub: named after this hub XR
    local of="$tests/observed/$o"; [ -f "$tests/observed/$storage/$o" ] && of="$tests/observed/$storage/$o"
    X="$xrname" yq '.metadata.name = strenv(X)' "$of" >"$res.observed.yaml"
    observed=(--observed-resources="$res.observed.yaml")
  fi

  if ! "$XP" render "${engine_flags[@]}" --timeout=5m -x -r ${observed[@]+"${observed[@]}"} --required-resources="$all_envs" \
       --xrd="$xrd" \
       "$xr" "$comp" "$out/functions.yaml" >"$res" 2>"$res.err"; then
    err "crossplane render failed"; finish_case "$label" "$res.err"; return
  fi

  eq "XR name" "$xrname" "$cluster--$name"
  [ -n "$ns" ] || err "XR has no metadata.namespace (Bucket is a namespaced XR)"
  local sticky="$want"
  [ -n "$want" ] || want="$(physical_name "$env" "$region" "$ns" "$name")"

  # Function results: nothing fatal or warning.
  local bad
  bad="$(yq -N 'select(.kind == "Result" and .severity != "Normal") | .severity + ": " + .message' "$res")"
  [ -z "$bad" ] || err "function results: $bad"

  # Composed kinds, per storage.
  local kinds want_kinds bucket_av
  case "$storage" in
    gcs) bucket_av=storage.gcp.m.upbound.io/v1beta2
         want_kinds="kubernetes.m.crossplane.io/v1alpha1/Object $bucket_av/Bucket " ;;
    *)   bucket_av=s3.aws.m.upbound.io/v1beta1
         want_kinds="kubernetes.m.crossplane.io/v1alpha1/Object $bucket_av/Bucket ${retention:+$bucket_av/BucketLifecycleConfiguration }" ;;
  esac
  kinds="$(yq -N 'select(.kind != "Result" and .apiVersion != "'"$GROUP_VERSION"'") | .apiVersion + "/" + .kind' "$res" | sort | tr '\n' ' ')"
  eq "composed kinds" "$kinds" "$want_kinds"
  # Hub-wide uniqueness input: every composed object's kind/namespace/name.
  yq -N 'select(.kind != "Result") | .apiVersion + "/" + .kind + "\t" + (.metadata.namespace // "'"$ns"'") + "/" + .metadata.name' "$res" |
    sed "s#\$#\t$label#" >>"$out/hub-objects.tsv"

  local q_xr='select(.apiVersion == "'"$GROUP_VERSION"'" and .kind == "Bucket")'
  local q_b='select(.apiVersion == "'"$bucket_av"'" and .kind == "Bucket")'
  local q_l='select(.kind == "BucketLifecycleConfiguration")'
  local q_o='select(.kind == "Object")'
  local q_cm='select(.kind == "Object") | .spec.forProvider.manifest'

  # Physical name: convention, S3 + GCS rules, and the same value everywhere it is published.
  local ext
  ext="$(yq -N "$q_b | .metadata.annotations.\"crossplane.io/external-name\"" "$res")"
  eq "external-name" "$ext" "$want"
  # Collision check input: what the composition actually produced (sticky names are given, not derived).
  [ -n "$sticky" ] || printf '%s\t%s/%s/%s/%s\n' "$ext" "$env" "$region" "$ns" "$name" >>"$out/names.tsv"
  check_bucket_name "$ext"
  eq "XR status.bucketName" "$(yq -N "$q_xr | .status.bucketName" "$res")" "$want"
  eq "XR status.configMapName" "$(yq -N "$q_xr | .status.configMapName" "$res")" "$name-bucket"
  eq "XR Synced" "$(yq -N "$q_xr | .status.conditions[] | select(.type == \"Synced\") | .status" "$res")" "True"

  # Composed names derive from the hub XR name, so clusters sharing a logical name don't clash.
  eq "bucket MR name" "$(yq -N "$q_b | .metadata.name" "$res")" "$xrname"
  [ -z "$retention" ] || [ "$storage" = gcs ] || eq "lifecycle MR name" "$(yq -N "$q_l | .metadata.name" "$res")" "$xrname-lifecycle"
  eq "object name" "$(yq -N "$q_o | .metadata.name" "$res")" "$xrname-bucket"

  # Bucket MR
  eq "bucket namespace" "$(yq -N "$q_b | .metadata.namespace" "$res")" "$ns"
  eq "bucket providerConfigRef (EnvironmentConfig storageProviderConfig)" \
    "$(yq -N "$q_b | .spec.providerConfigRef.kind + \"/\" + .spec.providerConfigRef.name" "$res")" "ClusterProviderConfig/$spc"
  eq "bucket forceDestroy" "$(yq -N "$q_b | .spec.forProvider.forceDestroy" "$res")" "$([ "$env" = production ] && echo false || echo true)"
  case "$storage" in
    s3)
      eq "bucket region (providerRegion)" "$(yq -N "$q_b | .spec.forProvider.region" "$res")" "$preg"
      eq "bucket tags" "$(yq -N "$q_b | .spec.forProvider.tags | to_entries | map(.key + \"=\" + .value) | sort | join(\",\")" "$res")" \
        "stonekey.xyz/environment=$env,stonekey.xyz/logical-name=$name,stonekey.xyz/managed-by=crossplane,stonekey.xyz/namespace=$ns" ;;
    s3-compatible)
      eq "bucket region (providerRegion)" "$(yq -N "$q_b | .spec.forProvider.region" "$res")" "$preg"
      eq "bucket tags (none: the server has no bucket tagging)" "$(yq -N "$q_b | .spec.forProvider | has(\"tags\")" "$res")" "false" ;;
    gcs)
      eq "bucket location (providerRegion, upper case)" "$(yq -N "$q_b | .spec.forProvider.location" "$res")" "$(echo "$preg" | tr '[:lower:]' '[:upper:]')"
      eq "bucket uniformBucketLevelAccess" "$(yq -N "$q_b | .spec.forProvider.uniformBucketLevelAccess" "$res")" "true"
      eq "bucket publicAccessPrevention" "$(yq -N "$q_b | .spec.forProvider.publicAccessPrevention" "$res")" "enforced"
      eq "bucket labels" "$(yq -N "$q_b | .spec.forProvider.labels | to_entries | map(.key + \"=\" + .value) | sort | join(\",\")" "$res")" \
        "stonekey-environment=$(gcs_label_value "$env"),stonekey-logical-name=$(gcs_label_value "$name"),stonekey-managed-by=crossplane,stonekey-namespace=$(gcs_label_value "$ns")" ;;
  esac

  # ConfigMap contract with the workload chart (envFrom), delivered to the workload cluster.
  local want_keys="BUCKET_NAME,BUCKET_REGION,STORAGE_PROVIDER"
  [ "$storage" = gcs ] || want_keys="${endpoint:+AWS_ENDPOINT_URL,}AWS_REGION,$want_keys"
  eq "object providerConfigRef (the workload cluster)" "$(yq -N "$q_o | .spec.providerConfigRef.kind + \"/\" + .spec.providerConfigRef.name" "$res")" "ClusterProviderConfig/$cluster"
  eq "configmap kind" "$(yq -N "$q_cm | .apiVersion + \"/\" + .kind" "$res")" "v1/ConfigMap"
  eq "configmap name" "$(yq -N "$q_cm | .metadata.name" "$res")" "$name-bucket"
  eq "configmap namespace" "$(yq -N "$q_cm | .metadata.namespace" "$res")" "$ns"
  eq "configmap keys" "$(yq -N "$q_cm | .data | keys | sort | join(\",\")" "$res")" "$want_keys"
  eq "configmap BUCKET_NAME" "$(yq -N "$q_cm | .data.BUCKET_NAME" "$res")" "$want"
  eq "configmap STORAGE_PROVIDER" "$(yq -N "$q_cm | .data.STORAGE_PROVIDER" "$res")" "$storage"
  eq "configmap BUCKET_REGION (providerRegion)" "$(yq -N "$q_cm | .data.BUCKET_REGION" "$res")" "$preg"
  if [ "$storage" != gcs ]; then
    eq "configmap AWS_REGION (providerRegion)" "$(yq -N "$q_cm | .data.AWS_REGION" "$res")" "$preg"
    [ -z "$endpoint" ] || eq "configmap AWS_ENDPOINT_URL (storageEndpoint)" "$(yq -N "$q_cm | .data.AWS_ENDPOINT_URL" "$res")" "$endpoint"
  fi

  # Lifecycle, only when requested: its own MR on S3, a rule on the bucket on GCS.
  if [ "$storage" = gcs ]; then
    if [ -n "$retention" ]; then
      eq "lifecycle rule" "$(yq -N "$q_b | .spec.forProvider.lifecycleRule[0] | .action.type + \"@\" + (.condition.age | tostring)" "$res")" "Delete@$retention"
    else
      eq "no lifecycle rule" "$(yq -N "$q_b | .spec.forProvider | has(\"lifecycleRule\")" "$res")" "false"
    fi
  elif [ -n "$retention" ]; then
    eq "lifecycle days" "$(yq -N "$q_l | .spec.forProvider.rule[0].expiration[0].days" "$res")" "$retention"
    eq "lifecycle region" "$(yq -N "$q_l | .spec.forProvider.region" "$res")" "$preg"
    eq "lifecycle bucketRef" "$(yq -N "$q_l | .spec.forProvider.bucketRef.name" "$res")" "$(yq -N "$q_b | .metadata.name" "$res")"
    eq "lifecycle providerConfigRef" "$(yq -N "$q_l | .spec.providerConfigRef.name" "$res")" "$spc"
  fi

  # Schema validation of the XR and every composed resource.
  yq 'select(.kind != "Result")' "$res" >"$res.resources"
  "$XP" resource validate "${validate_flags[@]}" "$out/extensions.yaml" "$res.resources" >"$res.validate" 2>&1 ||
    err "crossplane resource validate failed"
  finish_case "$label [$storage] -> $ext" "$res.validate"
}

n_real=0
: >"$out/hub-objects.tsv"
for c in "${clusters[@]}"; do
  envf="$out/envs/$c.yaml"
  echo "== $c ($(yq '.data.provider + " " + .data.env + "/" + .data.region + ", storage " + .data.storage' "$envf"))"
  if [[ " ${fixture_clusters[*]} " == *" $c "* ]]; then
    for xr in "$tests"/xrs/*.yaml; do
      hub="$out/renders/hub-$c-$(basename "$xr")"; hubify "$xr" "$c" "$hub"
      render_case "$c/fixture/$(basename "$xr" .yaml)" "$hub" "$c"
    done
  fi
  for f in "$scratch"/clusters/*/*/*/"$c"/*/*/*/claims/*.yaml; do
    [ "$(yq 'select(di == 0) | .apiVersion + "/" + .kind' "$f")" = "$GROUP_VERSION/Bucket" ] || continue
    rel="${f#"$scratch/clusters/"}"
    # The renderer's path must agree with the inventory (clusters/<provider>/<env>/<region>/<cluster>/...),
    # and so must the labels and selector it put on the XR.
    [ "${rel%%/"$c"/*}" = "$(yq '.data.provider + "/" + .data.env + "/" + .data.region' "$envf")" ] ||
      err "path provider/env/region '${rel%%/"$c"/*}' disagrees with the inventory"
    eq "renderer storage label" "$(yq '.metadata.labels."stonekey.xyz/storage"' "$f")" "$(envdata "$c" storage)"
    eq "renderer provider label" "$(yq '.metadata.labels."stonekey.xyz/provider"' "$f")" "$(envdata "$c" provider)"
    render_case "$c/tenant/${rel#*/"$c"/}" "$f" "$c"
    n_real=$((n_real + 1))
  done
done
[ "$n_real" -gt 0 ] || { err "no Bucket claims rendered for $tenant_repo"; finish_case "real tenant Buckets"; }

# --- 3. cross-checks -----------------------------------------------------------------------------
echo "== naming"
dups="$(sort -u "$out/names.tsv" | cut -f1 | sort | uniq -d | paste -sd, -)"
[ -z "$dups" ] || err "physical names shared by different (env, region, namespace, name): $dups"
finish_case "$(sort -u "$out/names.tsv" | wc -l | tr -d ' ') distinct (env, region, namespace, name) -> distinct physical names"

# One hub holds every cluster's XRs and composed objects: kind + namespace/name must be unique.
dups="$(cut -f1,2 "$out/hub-objects.tsv" | sort | uniq -d | tr '\t' ' ' | paste -sd, -)"
[ -z "$dups" ] || err "hub objects that would collide: $dups"
finish_case "$(wc -l <"$out/hub-objects.tsv" | tr -d ' ') composed hub objects across ${#clusters[@]} clusters -> no kind/namespace/name collisions"

# Names in use must never change (they're real buckets): pinned here on purpose. Logical regions
# are hashed, so a name is the same whichever storage serves the region: rendered under all three.
synthetic_env() { # <cluster> <env> <logical region> <storage>
  local p preg
  case "$4" in s3) p=eks ;; s3-compatible) p=rke2 ;; gcs) p=gke ;; esac
  preg="$(R="$3" P="$p" yq '.regions[strenv(R)].providers[strenv(P)]' "$infra/platform/inventory/regions.yaml")"
  C="$1" EN="$2" R="$3" P="$p" PR="$preg" S="$4" yq -n '
    {"apiVersion": "apiextensions.crossplane.io/v1beta1", "kind": "EnvironmentConfig",
     "metadata": {"name": strenv(C), "labels": {"stonekey.xyz/cluster": strenv(C)}},
     "data": {"cluster": strenv(C), "env": strenv(EN), "region": strenv(R), "provider": strenv(P),
              "providerRegion": strenv(PR), "storage": strenv(S),
              "storageProviderConfig": ({"s3": "default", "s3-compatible": "s3-compatible", "gcs": "gcp"}[strenv(S)]),
              "providerConfig": strenv(C)}}'
}
for k in "production eu-central example-tenant-assets-5ec4c8b0" "production us-east example-tenant-assets-69a22069"; do
  set -- $k
  eq "physical name of example-tenant/assets in $1/$2" "$(physical_name "$1" "$2" example-tenant assets)" "$3"
  for s in s3 s3-compatible gcs; do
    c="known-$2-$s"; synthetic_env "$c" "$1" "$2" "$s" >"$out/envs/$c.yaml"
    { cat "$all_envs"; echo "---"; cat "$out/envs/$c.yaml"; } >"$out/known-envs.yaml"
    printf 'apiVersion: %s\nkind: Bucket\nmetadata: { name: assets, namespace: example-tenant }\nspec: {}\n' "$GROUP_VERSION" >"$out/known.yaml"
    hubify "$out/known.yaml" "$c" "$out/renders/hub-$c.yaml"
    r="$out/renders/known-$2-$s"
    if comp="$(select_composition "$out/renders/hub-$c.yaml" 2>"$r.err")" &&
       "$XP" render "${engine_flags[@]}" --timeout=5m --required-resources="$out/known-envs.yaml" \
         "$out/renders/hub-$c.yaml" "$comp" "$out/functions.yaml" >"$r.yaml" 2>"$r.err"; then
      eq "rendered external-name" "$(yq -N 'select(.kind == "Bucket" and .apiVersion != "'"$GROUP_VERSION"'") | .metadata.annotations."crossplane.io/external-name"' "$r.yaml")" "$3"
    else
      err "crossplane render failed"
    fi
    finish_case "example-tenant/assets in $1/$2 stays $3 (bucket-$s)" "$r.err"
  done
done

# --- 4. negative cases ---------------------------------------------------------------------------
echo "== must fail"
for f in "$tests"/invalid/*.yaml; do
  v="$out/invalid-$(basename "$f" .yaml).validate"
  "$XP" resource validate "${validate_flags[@]}" "$out/extensions.yaml" "$f" >"$v" 2>&1 && err "validate accepted it"
  grep -qF "$(yq ".metadata.annotations.\"$T/expect-error\"" "$f")" "$v" || err "expected error '$(yq ".metadata.annotations.\"$T/expect-error\"" "$f")' not reported"
  finish_case "invalid/$(basename "$f") rejected by validate" "$v"
done

must_fail_render() { # <label> <xr> <required resources> <expected error text> [composition]
  local r
  r="$out/renders/fail-$(echo "$1" | tr ' /' '__')"
  if "$XP" render "${engine_flags[@]}" --timeout=5m --required-resources="$3" \
       "$2" "${5:-$platform/xrds/bucket/composition-s3.yaml}" "$out/functions.yaml" >"$r.yaml" 2>"$r.err"; then
    err "render succeeded"
  fi
  grep -qF "$4" "$r.err" || err "render did not report '$4'"
  finish_case "$1" "$r.err"
}
hubify "$tests/xrs/minimal.yaml" "${clusters[0]}" "$out/renders/hub-broken-1.yaml"
C=broken-1 yq -i '.metadata.labels."stonekey.xyz/cluster" = strenv(C) | .metadata.name = "broken-1--exports"' "$out/renders/hub-broken-1.yaml"
must_fail_render "EnvironmentConfig without region fails the render" \
  "$out/renders/hub-broken-1.yaml" "$tests/envs/missing-region.yaml" "must set data.env, data.region, data.providerRegion"
hubify "$tests/xrs/minimal.yaml" "${clusters[0]}" "$out/renders/hub-not-registered.yaml"
yq -i '.metadata.labels."stonekey.xyz/cluster" = "not-registered" | .metadata.name = "not-registered--exports"' "$out/renders/hub-not-registered.yaml"
must_fail_render "XR for a cluster with no EnvironmentConfig fails the render" \
  "$out/renders/hub-not-registered.yaml" "$all_envs" "expected exactly one required resource, got 0"
yq 'del(.metadata.labels."stonekey.xyz/logical-name")' "$out/renders/hub-${fixture_clusters[0]}-minimal.yaml" >"$out/renders/hub-no-label.yaml"
must_fail_render "XR without the logical-name label fails the render" \
  "$out/renders/hub-no-label.yaml" "$all_envs" "must carry the stonekey.xyz/logical-name label"
# Each composition refuses a cluster of another storage (a hand-edited or stale selector).
for s in s3 s3-compatible gcs; do
  for c in "${clusters[@]}"; do [ "$(envdata "$c" storage)" != "$s" ] && { other="$c"; break; }; done
  hubify "$tests/xrs/minimal.yaml" "$other" "$out/renders/hub-mismatch-$s.yaml" "$s"
  must_fail_render "bucket-$s refuses $other (storage $(envdata "$other" storage))" \
    "$out/renders/hub-mismatch-$s.yaml" "$all_envs" "uses storage $(envdata "$other" storage), but this XR selected composition bucket-$s" \
    "$platform/xrds/bucket/composition-$s.yaml"
done

# --- 5. Configuration package -------------------------------------------------------------------
echo "== packaging"
"$infra/platform/hub/crossplane/configuration-build.sh" "$out/configuration" >"$out/configuration.log" 2>&1 || err "configuration-build.sh failed"
finish_case "Configuration package builds ($out/configuration/stonekey-platform.xpkg)" "$out/configuration.log"

# --- summary -------------------------------------------------------------------------------------
echo
if [ "${#failed[@]}" -eq 0 ]; then
  echo "PASS: $pass checks ($n_real real tenant Bucket renders). Output in ${out#"$infra/"}/"
else
  echo "FAILED: ${#failed[@]} of $((pass + ${#failed[@]})) checks"
  printf '  - %s\n' "${failed[@]}"
  exit 1
fi
