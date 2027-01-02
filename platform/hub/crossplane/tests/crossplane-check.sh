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
#      provider/function schemas (from claims);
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
#
# Env: DOCKER_HOST (default unix:///var/run/docker.sock), RENDER_ENGINE=podman|docker
# (default podman when the podman CLI exists, see platform/hub/crossplane/tests/bin/podman-render-engine.sh).
# JOBS=<n> cases at once (default 4). UPDATE=1 rewrites the expected output (tests/expected). Output lands in build/crossplane-check/. Exits non-zero on any failure.
set -euo pipefail
shopt -s nullglob

infra="$(cd "$(dirname "$0")/../../../.." && pwd)"
. "$infra/platform/render/shared.sh" # bucket_id
tests="$infra/platform/hub/crossplane/tests"
out="$infra/build/crossplane-check"
cache="$infra/build/.crossplane-cache"
platform="$infra/platform/hub/crossplane"
bucket_dir="$infra/claims/bucket"
xrd="$bucket_dir/definition.yaml" # the Bucket XRD (tenant contract); what a claim makes is next to it, the bucket itself in stored-bucket/
stored_xrd="$bucket_dir/stored-bucket/definition.yaml"
inventory="$infra/platform/inventory/clusters.yaml"
tenant_repo="$infra/tenant/example-service"
GROUP_VERSION="platform.stonekey.xyz/v1alpha1"
T=tests.stonekey.xyz # fixture annotation prefix

rm -rf "$out" && mkdir -p "$out/renders" "$out/envs" "$out/cases"

# --- tooling -----------------------------------------------------------------------------------
export DOCKER_HOST="${DOCKER_HOST:-unix:///var/run/docker.sock}"
if command -v crossplane >/dev/null 2>&1; then XP="$(command -v crossplane)"; else XP="$(mise -C "$infra" which crossplane)"; fi
grep -q 'version v4' <<<"$(yq --version 2>/dev/null)" || { echo "error: yq v4 required" >&2; exit 2; }
if command -v sha256sum >/dev/null 2>&1; then sha256() { sha256sum | cut -c1-64; }; else sha256() { shasum -a 256 | cut -c1-64; }; fi

# Render and validate with the same Crossplane version the cluster runs (platform/hub/addons/crossplane.yaml).
XP_VERSION="v$(yq '.spec.sources[0].targetRevision' "$infra/platform/hub/addons/crossplane.yaml")"
[ "$XP_VERSION" != "vnull" ] || { echo "error: no Crossplane version in platform/hub/addons/crossplane.yaml" >&2; exit 2; }
# The same images as xpkg.crossplane.io, whose downloads often time out. The hub does this with the ImageConfig in packages.yaml.
export CROSSPLANE_RENDER_IMAGE="ghcr.io/crossplane/crossplane:$XP_VERSION"
packages() { sed 's#xpkg\.crossplane\.io/#ghcr.io/#' "$platform/packages/packages.yaml"; }
engine="${RENDER_ENGINE:-$(command -v podman >/dev/null 2>&1 && echo podman || echo docker)}"
case "$engine" in
  podman) engine_flags=(--crossplane-binary="$tests/bin/podman-render-engine.sh") ;;
  docker) engine_flags=(--crossplane-image="$CROSSPLANE_RENDER_IMAGE") ;;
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
packages | yq 'select(.kind == "Function")' >"$out/functions.yaml"
# Schemas: the pinned Providers (plus their family providers, which own ClusterProviderConfig),
# the Functions (their Input schemas) and the XRDs.
{
  packages | yq 'select(.kind == "Provider" or .kind == "Function")'
  for fam in aws gcp; do
    echo "---"
    packages | F="$fam" yq 'select(.kind == "Provider" and (.spec.package | test("/provider-" + strenv(F) + "-")))
        | .metadata.name = "provider-family-" + strenv(F)
        | .spec.package |= sub("/provider-[a-z]+-[a-z0-9]+:", "/provider-family-" + strenv(F) + ":")' |
      yq 'select(di == 0)'
  done
  for d in "$infra"/claims/*/definition.yaml "$stored_xrd" "$platform/registration/definition.yaml" "$platform/postgres/definitions.yaml"; do echo "---"; cat "$d"; done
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

# A tenant claim as the renderer puts it on the hub. <storage> defaults to the cluster's.
hubify() { # <claim file> <cluster> <out file> [storage]
  NS="$(yq '.metadata.namespace' "$1")" C="$2" PR="$(envdata "$2" provider)" ST="${4:-$(envdata "$2" storage)}" SVC=example-api \
    yq --from-file "$infra/platform/render/hub-claim.yq" "$1" >"$3"
}

# The bucket behind a hub claim, as the renderer writes it.
stored() { # <hub claim> <cluster> <out file>
  local name ns; name="$(yq '.metadata.labels."stonekey.xyz/logical-name"' "$1")"; ns="$(yq '.metadata.namespace' "$1")"
  L="$name" E="$(envdata "$2" env)" R="$(envdata "$2" region)" PR="$(envdata "$2" providerRegion)" \
    ID="$(bucket_id "$(envdata "$2" provider)" "$(envdata "$2" env)" "$(envdata "$2" region)" "$ns" "$name")" \
    yq --from-file "$infra/platform/render/stored-bucket.yq" "$1" >"$3"
}

# What Crossplane does with spec.crossplane.compositionSelector: the Composition whose labels
# contain every selector label. Exactly one must match.
select_composition() { # <stored bucket> -> composition file
  local sel f matches=()
  sel="$(yq '.spec.crossplane.compositionSelector.matchLabels // {} | to_entries | map(.key + "=" + .value) | join(",")' "$1")"
  for f in "$bucket_dir"/stored-bucket/composition-*.yaml; do
    [ "$(S="$sel" yq '(strenv(S) | split(",")) - (.metadata.labels // {} | to_entries | map(.key + "=" + .value)) | length' "$f")" = 0 ] &&
      matches+=("$f")
  done
  [ "${#matches[@]}" = 1 ] || { echo "selector '$sel' matches ${#matches[@]} compositions" >&2; return 1; }
  echo "${matches[0]}"
}

# The real tenant's claims for every provider, rendered now into a scratch GitOps dir (never the live one).
scratch="$out/gitops"
if [ -d "$tenant_repo/.stonekey" ]; then
  REPOSITORY=example-org/example-service GITOPS_DIR="$scratch" NO_COMMIT=1 "$infra/platform/render/stonekey-render.sh" "$tenant_repo/.stonekey/example-api" >"$out/tenant-render.log" 2>&1 ||
    { echo "error: stonekey-render.sh failed for $tenant_repo (see ${out#"$infra/"}/tenant-render.log)" >&2; exit 1; }
fi

# The physical-name convention, written independently of the renderer (bucket_id in platform/render/shared.sh).
physical_name() { # <provider> <env> <logical region> <namespace> <name>
  local p h
  p="$(printf '%s-%s' "$4" "$5" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9-]+/-/g; s/-{2,}/-/g; s/google/ggl/g')"
  if [[ "$p" =~ ^(xn--|sthree|amzn-s3-demo-|goog) ]]; then p="sk-$p"; fi
  p="$(printf '%s' "${p:0:54}" | sed -E 's/-+$//')"
  h="$(printf '%s/%s/%s/%s/%s' "$@" | sha256 | cut -c1-8)"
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

# --- 1. platform manifests ----------------------------------------------------------------------
echo "== platform manifests"
manifests="$platform/packages/packages.yaml,$platform/config/provider-configs.yaml"
for d in "$infra"/claims/*/definition.yaml; do manifests+=",$d"; done
manifests+=",$stored_xrd,$platform/registration/definition.yaml,$platform/registration/composition.yaml"
for f in "$bucket_dir"/{,stored-bucket/}composition*.yaml "$infra"/claims/{secret,postgres}/composition.yaml "$platform/postgres/stored-postgres.yaml"; do manifests+=",$f"; done
for e in "$out"/envs-full/*.yaml; do manifests+=",$e"; done
if ! "$XP" resource validate "${validate_flags[@]}" "$out/extensions.yaml" "$manifests" >"$out/platform.validate" 2>&1; then
  err "crossplane resource validate failed"
fi
yq -e 'select(.kind == "Provider" and .metadata.name == "provider-kubernetes")' "$platform/packages/packages.yaml" >/dev/null 2>&1 ||
  err "provider-kubernetes is not pinned (it delivers ConfigMaps to workload clusters)"
for s in s3 s3-compatible gcs; do
  n="$(for f in "$bucket_dir"/stored-bucket/composition-*.yaml; do S="$s" yq 'select(.metadata.labels."stonekey.xyz/storage" == strenv(S)) | .metadata.name' "$f"; done | wc -l | tr -d ' ')"
  [ "$n" = 1 ] || err "$n Compositions labelled stonekey.xyz/storage=$s, want exactly 1"
done
finish_case "validate packages, provider configs, XRDs, compositions (one per storage), EnvironmentConfigs" "$out/platform.validate"

# What Argo CD applies on the hub is the tree publish-platform.sh assembles (gitops/platform/hub):
# it must carry the XRD, every composition and the emulators, and none of these test fixtures.
pub="$out/published"
NO_COMMIT=1 GITOPS_DIR="$pub" "$infra/platform/render/publish-platform.sh" >"$out/publish.log" 2>&1 || err "publish-platform.sh failed"
for f in crossplane/xrds/{bucket,postgres,secret,stored-bucket}/definition.yaml crossplane/xrds/{bucket,postgres,secret}/composition.yaml emulators/openbao/openbao.yaml; do
  [ -f "$pub/platform/hub/$f" ] || err "published hub tree has no $f"
done
for f in "$bucket_dir"/stored-bucket/composition-*.yaml; do
  [ -f "$pub/platform/hub/crossplane/xrds/stored-bucket/$(basename "$f")" ] || err "published hub tree has no $(basename "$f")"
done
[ -z "$(find "$pub/platform" -path '*/tests/*' -o -type f ! -name '*.yaml' 2>/dev/null)" ] || err "published platform tree holds tests or non-manifests"
finish_case "published hub tree: XRD + compositions + emulators, manifests only" "$out/publish.log"

# --- 2. render + assert + validate --------------------------------------------------------------
# A claim, with a hub's EnvironmentConfigs and one bucket on it, which is Ready or not.
use_bucket() { # <hub claim> <stored bucket> <True|False> <out file>
  { cat "$all_envs"; echo "---"; R="$3" yq '.status.conditions = [{"type": "Ready", "status": strenv(R), "reason": "Test", "lastTransitionTime": "2026-01-01T00:00:00Z"}]' "$2"; } >"$4.found"
  "$XP" render "${engine_flags[@]}" --timeout=5m -x -r --required-resources="$4.found" --xrd="$xrd" "$1" "$bucket_dir/composition.yaml" "$out/functions.yaml" >"$4"
}
render_case() { # <label> <hub claim> <cluster> <stored bucket>: the bucket, then the claim that uses it
  local label="$1" xr="$2" cluster="$3" bucket="$4" id res comp
  id="$(echo "$label" | tr '/ ' '__')"; res="$out/renders/$id.yaml"

  # Inputs
  local ns name xrname env region storage want
  ns="$(yq '.metadata.namespace // ""' "$xr")"; xrname="$(yq '.metadata.name' "$xr")"
  name="$(yq '.metadata.labels."stonekey.xyz/logical-name" // ""' "$xr")"
  env="$(envdata "$cluster" env)"; region="$(envdata "$cluster" region)"; storage="$(envdata "$cluster" storage)"

  if ! comp="$(select_composition "$bucket" 2>"$res.err")"; then
    err "composition selection failed"; finish_case "$label" "$res.err"; return
  fi
  eq "selected composition" "$(yq '.metadata.name' "$comp")" "stored-bucket-$storage"
  if ! "$XP" render "${engine_flags[@]}" --timeout=5m -x -r --xrd="$stored_xrd" "$bucket" "$comp" "$out/functions.yaml" >"$res.stored" 2>"$res.err" ||
     ! use_bucket "$xr" "$bucket" True "$res.claim" 2>"$res.err"; then
    err "crossplane render failed"; finish_case "$label" "$res.err"; return
  fi
  cat "$res.stored" "$res.claim" >"$res"

  eq "XR name" "$xrname" "$cluster--$name"
  [ -n "$ns" ] || err "XR has no metadata.namespace (Bucket is a namespaced XR)"
  want="$(physical_name "$(envdata "$cluster" provider)" "$env" "$region" "$ns" "$name")"

  # Function results: nothing fatal or warning.
  local bad
  bad="$(yq -N 'select(.kind == "Result" and .severity != "Normal") | .severity + ": " + .message' "$res")"
  [ -z "$bad" ] || err "function results: $bad"

  # Hub-wide uniqueness input: every composed object's kind/namespace/name.
  yq -N 'select(.kind != "Result") | .apiVersion + "/" + .kind + "\t" + (.metadata.namespace // "'"$ns"'") + "/" + .metadata.name' "$res" |
    sed "s#\$#\t$label#" >>"$out/hub-objects.tsv"

  local q_xr='select(.apiVersion == "'"$GROUP_VERSION"'" and .kind == "Bucket")'
  local q_b='select(.metadata.annotations."crossplane.io/composition-resource-name" == "bucket")'
  local q_cm='select(.kind == "Object") | .spec.forProvider.manifest'

  # Physical name: convention, S3 + GCS rules, and the same value everywhere it is published.
  local ext
  ext="$(yq -N "$q_b | .metadata.annotations.\"crossplane.io/external-name\"" "$res")"
  eq "external-name" "$ext" "$want"
  # Collision check input: what the composition actually produced.
  printf '%s\t%s/%s/%s/%s/%s\n' "$ext" "$(envdata "$cluster" provider)" "$env" "$region" "$ns" "$name" >>"$out/names.tsv"
  check_bucket_name "$ext"
  eq "XR status.bucketName" "$(yq -N "$q_xr | .status.bucketName" "$res")" "$want"
  eq "configmap BUCKET_NAME" "$(yq -N "$q_cm | .data.BUCKET_NAME" "$res")" "$want"
  eq "XR Synced" "$(yq -N "$q_xr | .status.conditions[] | select(.type == \"Synced\") | .status" "$res")" "True"

  # Safety: never public, encrypted, and in production old versions kept for 30 days.
  local safety="" old="" want_safety="" want_old=""
  case "$storage" in
    s3)
      safety="$(yq -N 'select(.kind == "BucketPublicAccessBlock") | .spec.forProvider | [.blockPublicAcls, .blockPublicPolicy, .ignorePublicAcls, .restrictPublicBuckets, .bucketRef.name] | join(" ")' "$res" | grep .)"
      safety+=" $(yq -N 'select(.kind == "BucketServerSideEncryptionConfiguration") | .spec.forProvider | .rule[0].applyServerSideEncryptionByDefault.sseAlgorithm + " " + .bucketRef.name' "$res")"
      want_safety="true true true true $want AES256 $want"
      old="$(yq -N 'select(.kind == "BucketVersioning") | .spec.forProvider | .versioningConfiguration.status + " " + .bucketRef.name' "$res")"
      old+="$(yq -N 'select(.kind == "BucketLifecycleConfiguration") | .spec.forProvider.rule[] | select(.noncurrentVersionExpiration) | " " + .status + " " + .noncurrentVersionExpiration[0].noncurrentDays' "$res")"
      [ "$env" != production ] || want_old="Enabled $want Enabled 30" ;;
    gcs)
      safety="$(yq -N "$q_b | .spec.forProvider | .publicAccessPrevention + \" \" + .uniformBucketLevelAccess" "$res")"
      want_safety="enforced true"
      old="$(yq -N "$q_b | .spec.forProvider | .versioning.enabled // \"\"" "$res")"
      old+="$(yq -N "$q_b | .spec.forProvider.lifecycleRule // [] | .[] | select(.condition.daysSinceNoncurrentTime) | \" \" + .condition.daysSinceNoncurrentTime" "$res")"
      [ "$env" != production ] || want_old="true 30" ;;
    s3-compatible) ;; # Garage has no such settings
    *) safety="none written" want_safety="rules for storage '$storage', here" ;;
  esac
  eq "safety" "$safety" "$want_safety"
  eq "old versions" "$old" "$want_old"

  # On Google, who may use the bucket: the service that claims it, and nobody else.
  if [ "$storage" = gcs ]; then
    eq "access" "$(yq -N 'select(.kind == "BucketIAMMember") | .spec.forProvider | .bucket + " " + .role + " " + .member' "$res")" \
      "$want roles/storage.objectUser principal://iam.googleapis.com/projects/$(envdata "$cluster" projectNumber)/locations/global/workloadIdentityPools/$(envdata "$cluster" projectID).svc.id.goog/subject/ns/$ns/sa/$(yq '.metadata.labels."stonekey.xyz/service"' "$xr")"
  fi

  # On S3, the same: a permission on that service's role, for this bucket only.
  if [ "$storage" = s3 ]; then
    eq "access" "$(yq -N 'select(.kind == "RolePolicy") | .spec.forProvider | .roleRef.name + " " + (.policy | from_json | [.Statement[] | .Effect + " " + ([.Action] | flatten | join(",")) + " " + .Resource] | join(" "))' "$res")" \
      "$cluster--$(yq '.metadata.labels."stonekey.xyz/service"' "$xr") Allow s3:GetObject,s3:PutObject,s3:DeleteObject,s3:AbortMultipartUpload arn:aws:s3:::$want/* Allow s3:ListBucket arn:aws:s3:::$want"
  fi

  # Everything else: the whole output of two claims per cluster, against a reviewed file. The third has
  # a name GCS labels do not allow.
  case "$label" in
    */fixture/minimal | */fixture/lifecycle | gke-*/fixture/dotted-name)
      local expected="$tests/expected/$cluster-${label##*/}.yaml"
      yq 'select(.kind != "Result") | del(.metadata.ownerReferences, .spec.crossplane.resourceRefs, .status.conditions)' "$res" >"$res.expected"
      [ -z "${UPDATE:-}" ] || cp "$res.expected" "$expected"
      diff -u "$expected" "$res.expected" >"$res.diff" 2>&1 || err "differs from ${expected#"$infra/"}; if intended, rerun with UPDATE=1 and review: $(cat "$res.diff")" ;;
  esac

  # Schema validation of the XR and every composed resource.
  yq 'select(.kind != "Result")' "$res" >"$res.resources"
  "$XP" resource validate "${validate_flags[@]}" "$out/extensions.yaml" "$res.resources" >"$res.validate" 2>&1 ||
    err "crossplane resource validate failed"
  finish_case "$label [$storage] -> $ext" "$res.validate"
}

# Each case waits on containers most of the time, so several run at once. A case prints one ok or FAIL
# line into its own file; collect shows them in order.
JOBS="${JOBS:-4}" n_cases=0
queue() { # <render_case arguments>
  n_cases=$((n_cases + 1))
  render_case "$@" >"$out/cases/$(printf %03d "$n_cases")" 2>&1 &
  errs=() # the case took them along
  while [ "$(jobs -rp | wc -l)" -ge "$JOBS" ]; do sleep 0.1; done
}
collect() {
  local f
  wait
  for f in "$out"/cases/*; do
    cat "$f"
    if grep -q '^  ok    ' "$f"; then pass=$((pass + 1))
    else failed+=("$(sed -n 's/^  FAIL  //p' "$f" | grep . || echo "case ${f##*/} died")"); fi
  done
}

n_real=0
: >"$out/hub-objects.tsv"
for c in "${clusters[@]}"; do
  envf="$out/envs/$c.yaml"
  echo "queued $c ($(yq '.data.provider + " " + .data.env + "/" + .data.region + ", storage " + .data.storage' "$envf"))"
  if [[ " ${fixture_clusters[*]} " == *" $c "* ]]; then
    for xr in "$tests"/xrs/*.yaml; do
      hub="$out/renders/hub-$c-$(basename "$xr")"; hubify "$xr" "$c" "$hub"; stored "$hub" "$c" "$hub.stored"
      queue "$c/fixture/$(basename "$xr" .yaml)" "$hub" "$c" "$hub.stored"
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
    b="$(grep -lF "stonekey.xyz/logical-name: $(yq '.metadata.labels."stonekey.xyz/logical-name"' "$f")" "$scratch/clusters/${rel%%/"$c"/*}"/_buckets/*.yaml)"
    queue "$c/tenant/${rel#*/"$c"/}" "$f" "$c" "$b"
    n_real=$((n_real + 1))
  done
done
collect
[ "$n_real" -gt 0 ] || { err "no Bucket claims rendered for $tenant_repo"; finish_case "real tenant Buckets"; }

# Secrets: one composition for every kind of cluster. The path must be this service's, in this environment.
printf 'apiVersion: %s\nkind: Secret\nmetadata: { name: db, namespace: team--a }\nspec: { keys: [DB_USER, DB_PASSWORD] }\n' "$GROUP_VERSION" >"$out/secret.yaml"
for c in "${fixture_clusters[@]}"; do
  hubify "$out/secret.yaml" "$c" "$out/renders/hub-$c-secret.yaml"; r="$out/renders/$c-secret.yaml"
  "$XP" render "${engine_flags[@]}" --timeout=5m -x --required-resources="$all_envs" --xrd="$infra/claims/secret/definition.yaml" \
    "$out/renders/hub-$c-secret.yaml" "$infra/claims/secret/composition.yaml" "$out/functions.yaml" >"$r" 2>"$r.err" || err "crossplane render failed: $(cat "$r.err")"
  path="team--a/example-api/$(envdata "$c" env)/db"
  eq "who may read it" "$(yq -N 'select(.kind == "AuthBackendRole") | .spec.forProvider | .backend + " " + .roleName + " " + .boundSubject + " " + (.boundAudiences + .tokenPolicies | join(" "))' "$r")" \
    "$c team--a--db system:serviceaccount:team--a:example-api openbao $c--team--a--db"
  eq "what they may read" "$(yq -N 'select(.kind == "Policy") | .spec.forProvider | .name + ": " + (.policy | trim)' "$r")" "$c--team--a--db: path \"secret/data/$path\" { capabilities = [\"read\"] }"
  eq "what is mounted" "$(yq -N 'select(.kind == "Object") | .spec.forProvider.manifest | .kind + " " + .metadata.namespace + "/" + .metadata.name + " " + (.spec.parameters | .baoAuthMountPath + " " + .roleName
    + (.objects | from_yaml | [.[] | " " + .objectName + "=" + .secretPath + ":" + .secretKey] | join("")))' "$r")" \
    "SecretProviderClass team--a/db-secret $c team--a--db DB_USER=secret/data/$path:DB_USER DB_PASSWORD=secret/data/$path:DB_PASSWORD"
  eq "clusters written to" "$(yq -N 'select(.kind == "Object") | .spec.providerConfigRef.name' "$r" | sort -u)" "$c"
  yq -N '.apiVersion + "/" + .kind + "\t" + (.metadata.namespace // "team--a") + "/" + .metadata.name + "\t'"$c"'/secret"' "$r" >>"$out/hub-objects.tsv"
  eq "where to enter the values" "$(yq -N 'select(.apiVersion == "'"$GROUP_VERSION"'") | .status.path' "$r")" "$path"
  "$XP" resource validate "${validate_flags[@]}" "$out/extensions.yaml" "$r" >"$r.validate" 2>&1 || err "crossplane resource validate failed"
  finish_case "$c/secret -> $path" "$r.validate"
done

# A cluster the hub registers by itself, in the states it goes through. The logins' tokens reach a composition in a way `crossplane render` can't
# imitate, so the test writes them into the one line that reads them.
reg="$platform/registration"; { cat "$tests/registration/hub.yaml"; echo "---"; cat "$all_envs"; } >"$out/registration-hub.yaml"
register() { # <name> <what is there already, as JSON by composition name>
  r="$out/renders/registration-$1.yaml"
  sed "s|{{- \$made := .*|{{- \$made := \`$2\` \| fromJson }}|" "$reg/composition.yaml" >"$r.composition"
  grep -qF '$made := `' "$r.composition" || err "no line with \$made in the composition"
  "$XP" render "${engine_flags[@]}" --timeout=5m -x --required-resources="$out/registration-hub.yaml" --xrd="$reg/definition.yaml" \
    "$tests/registration/cluster.yaml" "$r.composition" "$out/functions.yaml" >"$r" 2>"$r.err"
}
secret() { S="$1" yq -N 'select(.kind == "Secret" and .metadata.name == strenv(S)) | .data[] |= @base64d | .data[env(K)]' "$r"; } # K: which value
login='"connectionDetails": { "token": "dG9r", "ca": "Y2E=" }' ready='"resource": { "status": { "conditions": [{ "type": "Ready", "status": "True" }] } }'
logins="\"argocd-login\": { $login }, \"crossplane-login\": { $login }"

register new '{}' || err "crossplane render failed: $(cat "$r.err")"
eq "before its logins are there, on the hub" "$(yq -N 'select(.kind == "Secret" or .kind == "AuthBackend") | .kind' "$r")" ""
eq "who may do what there" "$(yq -N 'select(.kind == "Object") | .spec.forProvider.manifest | select(.kind == "ClusterRoleBinding") | .roleRef.name + " " + .subjects[0].name' "$r" | sort)" \
  "$(printf '%s\n' "cluster-admin argocd" "stonekey-crossplane crossplane" "system:service-account-issuer-discovery system:unauthenticated")"
eq "what claims may make there" "$(yq -N 'select(.kind == "Object") | .spec.forProvider.manifest | select(.kind == "ClusterRole") | .rules[].resources[]' "$r" | paste -sd' ' -)" "configmaps secretproviderclasses namespaces rolebindings clusterroles"
eq "the service's address" "$(yq -N 'select(.kind == "Object") | .spec.forProvider.manifest | select(.kind == "EndpointSlice") | .metadata.namespace + " " + .endpoints[0].addresses[0] + ":" + .ports[0].port' "$r")" "openbao 172.18.0.3:30820"
eq "deleted with the registration" "$(yq -N 'select(.kind == "Object") | .spec.managementPolicies[]' "$r" | grep -cE '^(Delete|\*)$' || true)" 0
"$XP" resource validate "${validate_flags[@]}" "$out/extensions.yaml" "$r" >"$r.validate" 2>&1 || err "crossplane resource validate failed"
finish_case "registration, first its logins on the cluster" "$r.validate"

register made "{ $logins, \"public-keys\": { $ready } }" || err "crossplane render failed: $(cat "$r.err")"
eq "Argo CD's labels" "$(yq -N 'select(.kind == "Secret" and .metadata.namespace == "argocd") | .metadata.labels | with_entries(select(.key | test("^crossplane") | not)) | to_entries | .[] | .key + "=" + .value' "$r" | sort | paste -sd' ' -)" \
  "argocd.argoproj.io/secret-type=cluster stonekey.xyz/cluster=local-acceptance-1 stonekey.xyz/env=acceptance stonekey.xyz/provider=kind stonekey.xyz/region=eu-central stonekey.xyz/role=workload stonekey.xyz/without-tetragon=true"
eq "Argo CD's login" "$(K=server secret cluster-local-acceptance-1) $(K=config secret cluster-local-acceptance-1)" 'https://local-acceptance-1-lb:7443 {"tlsClientConfig":{"caData":"Y2E="},"bearerToken":"tok"}'
eq "Crossplane's login" "$(K=kubeconfig secret kubeconfig-local-acceptance-1 | yq -p json '.clusters[0].cluster.server + " " + .users[0].user.token')" "https://local-acceptance-1-lb:7443 tok"
eq "OpenBao's name for it" "$(yq -N 'select(.kind == "AuthBackend") | .metadata.annotations."crossplane.io/external-name"' "$r")" local-acceptance-1
eq "OpenBao" "$(yq -N 'select(.kind == "AuthBackend") | .spec.forProvider | .path + " " + .jwksUrl + " " + .jwksCaPem' "$r")" "local-acceptance-1 https://local-acceptance-1-lb:7443/openid/v1/jwks ca"
yq -N 'select(.metadata.namespace) | .apiVersion + "/" + .kind + "\t" + .metadata.namespace + "/" + .metadata.name + "\tregistration"' "$r" | grep -v '^v1/' >>"$out/hub-objects.tsv"
"$XP" resource validate "${validate_flags[@]}" "$out/extensions.yaml" "$r" >"$r.validate" 2>&1 || err "crossplane resource validate failed"
finish_case "registration, then the hub's side" "$r.validate"

# After a restart Crossplane no longer knows what this asks for, so it asks without it first.
all="{ $logins, \"argocd-cluster\": { $ready }, \"kubeconfig\": { $ready }, \"openbao\": { $ready } }"
register again "$all" || err "crossplane render failed: $(cat "$r.err")"
eq "the hub's side" "$(yq -N 'select(.kind == "Secret" or .kind == "AuthBackend") | .kind + "/" + .metadata.name' "$r" | sort | paste -sd' ' -)" \
  "AuthBackend/local-acceptance-1 Secret/cluster-local-acceptance-1 Secret/kubeconfig-local-acceptance-1"
finish_case "registration, all there already" "$r.err"

# What a composition leaves out is deleted, and with Argo CD's Secret all that runs on the cluster.
register lost "{ \"argocd-cluster\": { $ready }, \"kubeconfig\": { $ready }, \"openbao\": { $ready } }" && err "a login that is gone for a moment removes the cluster"
grep -q "everything stays as it is" "$r.err" || err "another error: $(cat "$r.err")"
finish_case "registration, kept when a login is missing for a moment"
yq -i 'select(.kind != "ClusterProviderConfig")' "$out/registration-hub.yaml"
register unconfigured "$all" && err "a ClusterProviderConfig that is gone for a moment removes the cluster"
grep -q "everything stays as it is" "$r.err" || err "another error: $(cat "$r.err")"
finish_case "registration, kept when its config is missing for a moment"

# The Postgres operator on each cluster, from the databases there are. BEFORE: how many run on local-dev-1 already.
pg="$platform/postgres"; op="$out/postgres-operators"; mkdir -p "$op"
for k in PostgresOperators StoredPostgres; do K="$k" yq 'select(.kind == "CompositeResourceDefinition" and .spec.names.kind == strenv(K))' "$pg/definitions.yaml" >"$op/$k.yaml"; done
yq 'select(.kind == "PostgresOperators")' "$pg/definitions.yaml" >"$op/xr.yaml"
operators() { # <name> <want: a line for each cluster> [<cluster>/<tenant> of each database, and @new while its namespace isn't ready]...
  local name="$1" want="$2" d n=0 got before=(); shift 2; r="$out/renders/postgres-$name.yaml"
  # One in another namespace is no database of ours. Nor is there an empty file, which the CLI refuses.
  N=elsewhere C=elsewhere T=elsewhere--elsewhere READY=true database >"$op/$name.yaml"
  for d in "$@"; do n=$((n + 1)); { echo "---"; N="db-$n" C="${d%%/*}" T="$(sed 's|.*/||; s|@.*||' <<<"$d")" READY="$([[ "$d" == *@new ]] && echo false || echo true)" database stonekey-postgres; } >>"$op/$name.yaml"; done
  if [ -n "${BEFORE:-}" ]; then
    yq -n '.apiVersion = "kubernetes.m.crossplane.io/v1alpha1" | .kind = "Object" | .metadata = {"name": "postgres-operator-local-dev-1", "namespace": "stonekey-postgres"}
      | .metadata.annotations."crossplane.io/composition-resource-name" = "local-dev-1" | .status.atProvider.manifest.spec.replicas = env(BEFORE)' >"$op/$name-before.yaml"
    before=(--observed-resources="$op/$name-before.yaml")
  fi
  "$XP" render "${engine_flags[@]}" --timeout=5m --required-resources="$op/$name.yaml" --xrd="$op/PostgresOperators.yaml" ${before[@]+"${before[@]}"} \
    "$op/xr.yaml" "$pg/composition.yaml" "$out/functions.yaml" >"$r" 2>"$r.err" || err "crossplane render failed: $(cat "$r.err")"
  eq "databases" "$(yq -N 'select(.kind == "PostgresOperators") | .metadata.name' "$r")" all
  got="$(yq -N 'select(.kind == "Object") | .spec.providerConfigRef.name + " " + (.spec.forProvider.manifest | .metadata.namespace + "/" + .metadata.name + " " + (.spec.replicas | tostring) + " "
    + (.spec.template.spec.containers[] | .name + " " + (.env[] | .name + "=" + .value)))' "$r" | sed 's|cnpg-system/cnpg-controller-manager \([01]\) manager WATCH_NAMESPACE=|\1 |' | sort)"
  eq "operators" "$got" "$want"
  eq "may delete the Deployment" "$(yq -N 'select(.kind == "Object") | .spec.managementPolicies // ["*"] | .[]' "$r" | grep -cE '^(Delete|\*)$' || true)" 0
  # Anything more in there would be taken from Argo CD, such as the image.
  eq "what it sets" "$(yq -N 'select(.kind == "Object") | .spec.forProvider.manifest | (.spec | keys | join(" ")) + " " + (.spec.template.spec | keys | join(" ")) + " " + (.spec.template.spec.containers[0] | keys | join(" "))' "$r" | sort -u)" \
    "${want:+replicas template containers env name}"
  "$XP" resource validate "${validate_flags[@]}" "$out/extensions.yaml" "$r,$op/$name.yaml" >"$r.validate" 2>&1 || err "crossplane resource validate failed"
  finish_case "postgres operator, $name" "$r.validate"
}
database() { IN="${1:-default}" yq -n '.apiVersion = "platform.stonekey.xyz/v1alpha1" | .kind = "StoredPostgres" | .metadata.name = strenv(N) | .metadata.namespace = strenv(IN)
  | .spec.cluster = strenv(C) | .spec.tenant = strenv(T) | .spec += {"name": strenv(N), "majorVersion": "18", "cpu": "100m", "memory": "512Mi", "diskSize": "10Gi"} | select(strenv(READY) == "true").status.namespaceReady = true'; }
operators none ""
operators one "local-dev-1 1 acme--shop--postgres" local-dev-1/acme--shop
operators two-of-one-team "local-dev-1 1 acme--shop--postgres" local-dev-1/acme--shop local-dev-1/acme--shop
operators teams-and-clusters "$(printf '%s\n' "local-acceptance-1 1 acme--shop--postgres" "local-dev-1 1 acme--shop--postgres,beta--web--postgres")" \
  local-dev-1/beta--web local-acceptance-1/acme--shop local-dev-1/acme--shop local-dev-1/beta--web
operators one-not-ready "local-dev-1 1 acme--shop--postgres" local-dev-1/acme--shop local-dev-1/beta--web@new local-acceptance-1/acme--shop@new
# After the last database: off, and never with an empty list, which is every namespace. Then it is Argo CD's alone again.
BEFORE=1 operators last-one-gone "local-dev-1 0 cnpg-system"
BEFORE=0 operators off-again ""
BEFORE=0 operators on-again "local-dev-1 1 acme--shop--postgres" local-dev-1/acme--shop

# A database, in the three states it goes through: nothing there yet, its namespace there, and its certificates too.
ready='"status": { "conditions": [{ "type": "Ready", "status": "True" }] }'
signed='"status": { "atProvider": { "certificate": "PEM" } }'
period=$(($(date +%s) / 2592000)) # of 30 days, each with its certificate
pg_database() { # <name> <namespaceReady so far> <what is there already, as JSON by composition name>
  r="$out/renders/stored-postgres-$1.yaml"
  N=main C=local-dev-1 T=acme--shop READY="$2" database stonekey-postgres >"$op/$1.yaml"
  echo "$3" | yq -p json -o json -I0 '.[] |= {"apiVersion": "kubernetes.m.crossplane.io/v1alpha1", "kind": "Object"} * . | to_entries | .[] | .key as $k
    | .value | .metadata = {"name": "main-" + $k, "namespace": "stonekey-postgres", "annotations": {"crossplane.io/composition-resource-name": $k}}' | awk '{ print "---"; print }' >"$r.before"
  "$XP" render "${engine_flags[@]}" --timeout=5m -x --observed-resources="$r.before" --xrd="$op/StoredPostgres.yaml" \
    "$op/$1.yaml" "$pg/stored-postgres.yaml" "$out/functions.yaml" >"$r" 2>"$r.err" || err "crossplane render failed: $(cat "$r.err")"
  on_cluster="$(yq -N 'select(.kind == "Object") | .spec.forProvider.manifest | .kind + "/" + .metadata.name' "$r" | sort | xargs)"
  in_openbao="$(yq -N 'select(.apiVersion == "*vault*") | .kind' "$r" | sort -u | xargs)"; said="$(yq -N 'select(.kind == "StoredPostgres") | .status.namespaceReady // false' "$r")"
  eq "in OpenBao" "$in_openbao" "Mount SecretBackendCert SecretBackendRole SecretBackendRootCert"
  eq "may delete on the cluster" "$(yq -N 'select(.kind == "Object") | .spec.managementPolicies // ["*"] | .[]' "$r" | grep -cE '^(Delete|\*)$' || true)" 0
  eq "a key in a description" "$(grep -c 'PRIVATE' "$r" || true)" 0
  "$XP" resource validate "${validate_flags[@]}" "$out/extensions.yaml" "$r" >"$r.validate" 2>&1 || err "crossplane resource validate failed"
}
first="Namespace/acme--shop--postgres RoleBinding/postgres-operator RoleBinding/stonekey-crossplane"
pg_database new false '{}'
eq "on the cluster" "$on_cluster" "$first"; eq "the namespace is ready" "$said" false
finish_case "stored postgres, first its namespace" "$r.validate"
pg_database no-rights false "{ \"namespace\": { $ready }, \"operator-rights\": {}, \"crossplane-rights\": { $ready } }"
eq "on the cluster" "$on_cluster" "$first"; eq "the namespace is ready" "$said" false
finish_case "stored postgres, not ready without the operator's rights" "$r.validate"
pg_database unsigned false "{ \"namespace\": { $ready }, \"operator-rights\": { $ready }, \"crossplane-rights\": { $ready } }"
eq "on the cluster" "$on_cluster" "CiliumNetworkPolicy/databases $first Secret/no-password"; eq "the namespace is ready" "$said" true
finish_case "stored postgres, no database without an authority" "$r.validate"
# Ready before, and nothing seen of it now: never taken back.
pg_database made true "{ \"authority-root\": { $signed }, \"copies-$period\": { $signed } }"
eq "the namespace is ready" "$said" true
yq 'select(.kind != "StoredPostgres") | del(.metadata.ownerReferences)' "$r" | sed "s/-$period/-PERIOD/g" >"$r.made"; want="$tests/expected/stored-postgres.yaml"
[ -z "${UPDATE:-}" ] || cp "$r.made" "$want"
diff "$want" "$r.made" >"$r.diff" || err "not as expected (UPDATE=1 writes it): $(cat "$r.diff")"
yq -N 'select(.metadata.namespace) | .apiVersion + "/" + .kind + "\t" + .metadata.namespace + "/" + .metadata.name + "\tpostgres"' "$r.made" >>"$out/hub-objects.tsv"
finish_case "stored postgres, as expected" "$r.validate"
cp "$r" "$op/first"; cp "$r.before" "$op/before"
# A new period: the certificate before stays in use until the new one is signed.
pg_database renewed true "{ \"authority-root\": { $signed }, \"copies-$((period - 1))\": { $signed } }"
eq "certificates" "$(yq -N 'select(.kind == "SecretBackendCert") | .metadata.name' "$r" | sort | xargs)" "main-copies-$((period - 1)) main-copies-$period"
eq "the one in use" "$(yq -N 'select(.kind == "Object" and .spec.references) | .spec.references[0].patchesFrom.name' "$r")" "main-copies-$((period - 1))"
finish_case "stored postgres, a new certificate isn't signed yet" "$r.validate"
pg_database renewed true "{ \"authority-root\": { $signed }, \"copies-$((period - 1))\": { $signed }, \"copies-$period\": { $signed } }"
eq "certificates" "$(yq -N 'select(.kind == "SecretBackendCert") | .metadata.name' "$r")" "main-copies-$period"
eq "the one in use" "$(yq -N 'select(.kind == "Object" and .spec.references) | .spec.references[0].patchesFrom.name' "$r")" "main-copies-$period"
finish_case "stored postgres, with its new certificate" "$r.validate"
# The team's second database makes the same things in the namespace, or the two would undo each other's.
yq -N 'select(.kind == "Object") | .spec.forProvider.manifest | select(.metadata.name != "main*")' "$op/first" >"$op/shared-1"
N=second C=local-dev-1 T=acme--shop READY=true database stonekey-postgres >"$op/second.yaml"
"$XP" render "${engine_flags[@]}" --timeout=5m --observed-resources="$op/before" --xrd="$op/StoredPostgres.yaml" "$op/second.yaml" "$pg/stored-postgres.yaml" "$out/functions.yaml" >"$r.second" 2>"$r.err" || err "crossplane render failed"
yq -N 'select(.kind == "Object") | .spec.forProvider.manifest | select(.metadata.name != "second*")' "$r.second" >"$op/shared-2"
diff "$op/shared-1" "$op/shared-2" >"$r.diff" || err "two databases of a team don't agree on their namespace: $(cat "$r.diff")"
eq "what only one of them has" "$(yq -N 'select(.kind == "Object") | .spec.forProvider.manifest | select(.metadata.name == "second*") | .kind + "/" + .metadata.name' "$r.second" | xargs)" "Secret/second-certificates Cluster/second"
finish_case "stored postgres, two databases of a team"

# The claim: who may use a database. The second service's login is too long for Postgres.
long="a-very-long-name-of-a-service-that-somebody-chose-for-it"
pg_claim() { # <service> <tenant of the database> <cluster of the database> <database's status, as JSON>
  r="$out/renders/postgres-claim-$1.yaml"
  S="$1" G="$GROUP_VERSION" yq -n '{"apiVersion": strenv(G), "kind": "Postgres", "metadata": {"name": "local-dev-1--orders", "namespace": "acme--shop", "labels": {"stonekey.xyz/logical-name": "orders",
    "stonekey.xyz/service": strenv(S), "stonekey.xyz/cluster": "local-dev-1"}}, "spec": {"majorVersion": "18"}}' >"$r.claim"
  N=orders C="$3" T="$2" READY=true database stonekey-postgres | T="$2" C="$3" STATUS="$4" yq '.metadata.labels = {"stonekey.xyz/tenant": strenv(T), "stonekey.xyz/logical-name": "orders", "stonekey.xyz/cluster": strenv(C)} | .status = (strenv(STATUS) | from_json)' >"$r.stored"
  "$XP" render "${engine_flags[@]}" --timeout=5m -x ${OBSERVED:+--observed-resources="$OBSERVED"} --required-resources="$r.stored" --xrd="$infra/claims/postgres/definition.yaml" \
    "$r.claim" "$infra/claims/postgres/composition.yaml" "$out/functions.yaml" >"$r" 2>"$r.err"
}
made() { yq -N "select(.kind == \"$1\") | .spec.forProvider | $2" "$r" | grep .; }
there() { K="$1" yq -N "select(.kind == \"Object\") | .spec.forProvider.manifest | select(.kind == strenv(K)) | $2" "$r" | grep .; }
logins=()
for s in api "$long-1" "$long-2"; do
  pg_claim "$s" acme--shop local-dev-1 '{"majorVersion": "18", "conditions": [{"type": "Ready", "status": "True"}]}' || err "crossplane render failed: $(cat "$r.err")"
  login="$(there ConfigMap .data.PGUSER)"; logins+=("$login"); at=postgres/local-dev-1/acme--shop/orders
  [ "${#login}" -le 63 ] || err "the login $login is longer than Postgres takes"
  eq "who may ask" "$(made AuthBackendRole '.backend + " " + .boundSubject + " " + (.boundAudiences + .tokenPolicies | join(" "))')" "local-dev-1 system:serviceaccount:acme--shop:$s openbao local-dev-1--acme--shop--orders-postgres"
  eq "what for" "$(made Policy '.name + ": " + (.policy | trim)')" "local-dev-1--acme--shop--orders-postgres: path \"$at/issue/$login\" { capabilities = [\"update\"] }"
  eq "what is signed" "$(made SecretBackendRole '[.backend, .name, (.allowedDomains | join(",")), .clientFlag, .serverFlag, .allowLocalhost, .allowIpSans, .maxTtl] | join(" ")')" "$at $login $login true false false false 3600"
  eq "what is mounted" "$(there SecretProviderClass '.metadata.namespace + "/" + .metadata.name + " " + (.spec.parameters | .baoAuthMountPath + " " + .roleName + (.objects | from_yaml
    | [.[] | " " + .objectName + "=" + .secretPath + ":" + .secretKey + ":" + .secretArgs.common_name] | join("")))')" \
    "acme--shop/orders-postgres-secret local-dev-1 acme--shop--orders-postgres login.pem=$at/issue/$login:certificate:$login ca.crt=$at/issue/$login:issuing_ca:$login"
  eq "who may read the key" "$(there SecretProviderClass '.spec.parameters.objects | from_yaml | .[0].filePermission')" 0440
  eq "who gets in" "$(there CiliumNetworkPolicy '.metadata.namespace + " " + .spec.endpointSelector.matchLabels."cnpg.io/cluster" + " " + (.spec.ingress | length) + " " + (.spec.ingress[0].fromEndpoints[0].matchLabels | to_entries | map(.value) | join("/"))')" \
    "acme--shop--postgres orders 1 $s/acme--shop"
  eq "what it is in the database" "$(there DatabaseRole '[.metadata.namespace, .spec.cluster.name, .spec.name, .spec.login, (.spec.inRoles | join(",")), .spec.disablePassword, .spec.superuser // "-"] | join(" ")')" "acme--shop--postgres orders $login true app true -"
  eq "what stays without the claim" "$(yq -N 'select(.kind == "Object") | .spec.forProvider.manifest.kind + " " + (.spec.managementPolicies // ["*"] | join(","))' "$r" | grep -vE '[ ,](\*|Delete)(,|$)')" "DatabaseRole Observe,Create,Update"
  eq "the variables" "$(there ConfigMap '.metadata.name + " " + (.data | to_entries | map(.key + "=" + .value) | join(" "))')" \
    "orders-postgres PGDATABASE=app PGHOST=orders-rw.acme--shop--postgres.svc PGPORT=5432 PGSSLCERT=/secrets/orders-postgres/login.pem PGSSLKEY=/secrets/orders-postgres/login.pem PGSSLMODE=verify-full PGSSLROOTCERT=/secrets/orders-postgres/ca.crt PGUSER=$login"
  eq "what the team sees" "$(yq -N 'select(.kind == "Postgres") | .status | [.majorVersion, .diskSize, .configMapName] | join(" ")' "$r")" "18 $(yq .spec.diskSize "$r.stored") orders-postgres"
  "$XP" resource validate "${validate_flags[@]}" "$out/extensions.yaml" "$r" >"$r.validate" 2>&1 || err "crossplane resource validate failed"
  finish_case "postgres claim of service $s" "$r.validate"
done
yq -N 'select(.kind != "Postgres") | .apiVersion + "/" + .kind + "\tacme--shop/" + .metadata.name + "\tpostgres-claim"' "$r" >>"$out/hub-objects.tsv"
eq "the logins" "${logins[*]}" "acme--shop--api acme--shop--a-very-long-name-of-a-service-that-somebod-93ff3288 acme--shop--a-very-long-name-of-a-service-that-somebod-df14881f"
finish_case "postgres claim, a long login is shortened and stays unique"
# All that the claim makes is there and ready. Then it is the database that counts.
pg_claim api acme--shop local-dev-1 '{}' || err "crossplane render failed: $(cat "$r.err")"
yq 'select(.kind != "Postgres") | .status.conditions = [{"type": "Ready", "status": "True", "reason": "Test", "lastTransitionTime": "2026-01-01T00:00:00Z"}]' "$r" >"$out/renders/postgres-claim.observed"
for is in True False; do
  OBSERVED="$out/renders/postgres-claim.observed" pg_claim api acme--shop local-dev-1 '{"conditions": [{"type": "Ready", "status": "'$is'"}]}' || err "crossplane render failed: $(cat "$r.err")"
  eq "with a database that is ready: $is" "$(yq -N 'select(.kind == "Postgres") | .status.conditions[] | select(.type == "Ready") | .status' "$r")" "$is"
done
finish_case "postgres claim, not ready before its database"
for other in "beta--web local-dev-1" "acme--shop local-acceptance-1"; do
  pg_claim api ${other% *} ${other#* } '{}' && err "it takes a database of $other"
  grep -q "found 0 databases" "$r.err" || err "another error: $(cat "$r.err")"
  finish_case "postgres claim, not with a database of ${other% *} on ${other#* }"
done

# --- 3. cross-checks -----------------------------------------------------------------------------
echo "== naming"
dups="$(sort -u "$out/names.tsv" | cut -f1 | sort | uniq -d | paste -sd, -)"
[ -z "$dups" ] || err "physical names shared by different (provider, env, region, namespace, name): $dups"
finish_case "$(sort -u "$out/names.tsv" | wc -l | tr -d ' ') distinct (provider, env, region, namespace, name) -> distinct physical names"

# The two S3 templates are copies: apart from the storage name, tags and the bucket's managementPolicies (Garage
# can't store tags), a fix to one belongs in both.
s3_template() {
  yq '.spec.pipeline[] | select(.step == "render") | .input.inline.template' "$bucket_dir/stored-bucket/$1.yaml" |
    sed -e '/# Safety/,/# End of safety/d' -e '/storageKind := /d' -e '/storagePC := /d' -e '/^ *tags:$/,/managed-by/d' -e '/# No tags of our own/d' \
      -e '/^ *managementPolicies: \[Observe, Create, \(Update, \)\{0,1\}LateInitialize\]$/d'
}
[ -n "$(s3_template composition-s3)" ] || err "no template in composition-s3.yaml"
diffs="$(diff <(s3_template composition-s3) <(s3_template composition-s3-compatible))" || err "composition-s3 and composition-s3-compatible differ: $diffs"
finish_case "the S3 and S3-compatible templates match"

# One hub holds every cluster's XRs and composed objects: kind + namespace/name must be unique.
dups="$(cut -f1,2 "$out/hub-objects.tsv" | sort | uniq -d | tr '\t' ' ' | paste -sd, -)"
[ -z "$dups" ] || err "hub objects that would collide: $dups"
finish_case "$(wc -l <"$out/hub-objects.tsv" | tr -d ' ') composed hub objects across ${#clusters[@]} clusters -> no kind/namespace/name collisions"

# The AWS roles come from the renderer, not a composition.
roles="$(printf '%s,' "$scratch"/clusters/_hub/*/tenants/*/*/*/*.yaml)"
[ -n "${roles%,}" ] || err "no AWS roles rendered"
"$XP" resource validate "${validate_flags[@]}" "$out/extensions.yaml" "${roles%,}" >"$out/roles.validate" 2>&1 || err "crossplane resource validate failed"
finish_case "validate the AWS roles" "$out/roles.validate"

# Crossplane turns on only the listed kinds. One that is missing would never be created on the hub.
used="$({ cut -f1 "$out/hub-objects.tsv"; yq -N '.apiVersion + "/" + .kind' "$scratch"/clusters/_hub/*/tenants/*/*/*/*.yaml; } | grep -v "^$GROUP_VERSION/" | awk -F/ '{ k = tolower($3); sub(/y$/, "ie", k); print k "s." $1 }' | sort -u)"
listed="$(yq -N 'select(.kind == "ManagedResourceActivationPolicy") | .spec.activate[]' "$platform/packages/packages.yaml" | sort -u)"
eq "kinds turned on in packages.yaml" "$listed" "$used"
finish_case "the kinds turned on are the kinds we create"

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
       "$2" "${5:-$bucket_dir/composition.yaml}" "$out/functions.yaml" >"$r.yaml" 2>"$r.err"; then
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
yq 'del(.metadata.labels."stonekey.xyz/service")' "$out/renders/hub-${fixture_clusters[0]}-secret.yaml" >"$out/renders/hub-no-service-secret.yaml"
must_fail_render "a secret without the service label fails the render" \
  "$out/renders/hub-no-service-secret.yaml" "$all_envs" "must carry the stonekey.xyz/service label" "$infra/claims/secret/composition.yaml"
one="$out/renders/hub-${fixture_clusters[0]}-minimal.yaml"
yq 'del(.metadata.labels."stonekey.xyz/service")' "$one" >"$out/renders/hub-no-service.yaml"
must_fail_render "a bucket claim without the service label fails the render" "$out/renders/hub-no-service.yaml" "$all_envs" "must carry the stonekey.xyz/service label"
# Whose bucket it is decides, not what the claim says.
yq '.metadata.labels."stonekey.xyz/tenant" = "someone--else"' "$one.stored" >"$out/theirs.yaml"
{ cat "$all_envs"; echo "---"; cat "$out/theirs.yaml"; } >"$out/theirs-found.yaml"
must_fail_render "a claim can't use another tenant's bucket" "$one" "$out/theirs-found.yaml" "found 0 buckets for claim"
yq '.metadata.namespace = "transaction-tracing"' "$one.stored" >"$out/fake.yaml"
{ cat "$all_envs"; echo "---"; cat "$out/fake.yaml"; } >"$out/fake-found.yaml"
must_fail_render "a bucket object in a tenant's own namespace doesn't count" "$one" "$out/fake-found.yaml" "found 0 buckets for claim"
use_bucket "$one" "$one.stored" False "$out/renders/waiting.yaml" 2>"$out/renders/waiting.err" || err "crossplane render failed"
eq "Ready" "$(yq -N 'select(.kind == "Bucket") | .status.conditions[] | select(.type == "Ready") | .status' "$out/renders/waiting.yaml")" False
finish_case "a claim isn't Ready before its bucket is" "$out/renders/waiting.err"

# --- summary -------------------------------------------------------------------------------------
echo
if [ "${#failed[@]}" -eq 0 ]; then
  echo "PASS: $pass checks ($n_real real tenant Bucket renders). Output in ${out#"$infra/"}/"
else
  echo "FAILED: ${#failed[@]} of $((pass + ${#failed[@]})) checks"
  printf '  - %s\n' "${failed[@]}"
  exit 1
fi
