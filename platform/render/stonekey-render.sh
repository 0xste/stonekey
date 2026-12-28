#!/usr/bin/env bash
# Platform renderer: the render step of a render-and-publish CI job (not included in this repo),
# also run locally.
# Tenant repos call it through their own thin wrapper (see tenant/example-service/scripts/render.sh).
#
#   stonekey-render.sh <service-dir>
#
# Reads from <service-dir>:
#   catalog-info.yaml                         service name + repository (stonekey.xyz/repository: <org>/<repo>)
#   deploy/base/values.yaml                   optional
#   deploy/base/claims/*.yaml                 optional infra claims (Bucket, ...)
#   deploy/env/<env>/values.yaml              optional
#   deploy/env/<env>/claims/*.yaml            optional; same filename replaces the base claim
#   deploy/env/<env>/<region>/values.yaml     optional; overrides for one placed region only
#   deploy/env/<env>/<region>/claims/*.yaml   optional
#
# Placement (SK-5, docs/platform/geo.md). Region is the only selector a team uses:
#   placement.regions: [global]   default: every (logical) region the env has in platform/inventory/regions.yaml
#   placement.regions: [<r>, ...] needs placement.regionalUnlock: "<reason>" (recorded for audit)
# It's read from base + env values. The platform resolves each (env, region) to the first cluster
# per provider (platform/inventory/clusters.yaml) that takes the repository. Any unknown env,
# unknown region, missing unlock, region folder for an unplaced region, or region no cluster can
# host fails the whole render before anything is written. No partial deploys.
#
# Values precedence (later wins):
#   chart defaults < target overlay < base < env < env/region < platform identity (global.*)
#
# Output, committed to the GitOps repo as stonekey-bot. The hub (management cluster) runs Argo CD
# and Crossplane; workload clusters run only the workloads.
#   clusters/<provider>/<env>/<region>/<cluster>/<org>/<repo>/<service>/{workload.yaml,RENDER_INFO}
#       -> the workload cluster
#   clusters/<provider>/<env>/<region>/<cluster>/<org>/<repo>/<service>/claims/*.yaml
#       -> the hub. Each claim becomes a hub XR named <cluster>--<name> in <namespace>, labelled
#          stonekey.xyz/{cluster,logical-name,tenant,provider,storage} (always overwritten), with
#          spec.crossplane.compositionSelector picking the composition for the cluster's storage
#   clusters/<provider>/<env>/<region>/<cluster>/_cluster/tenants/<namespace>.yaml
#       -> the workload cluster: Namespace (restricted Pod Security, tenant + gateway-access labels)
#   clusters/<provider>/_hub/tenants/<namespace>.yaml
#       -> the hub: Namespace for the tenant's XRs, AppProject <namespace> for every workload cluster of
#          the provider that hosts it, and AppProject <namespace>.claims for claims on the hub
# All of this service's previous output is replaced, so removed regions disappear.
#
# Env:
#   REPOSITORY  <org>/<repo> that was really fetched; beats catalog-info.yaml, which a tenant can edit
#   REPOSITORY_ID  the host's ID of that repository. Recorded on first render: a renamed repository keeps
#               its folder, and another repository can't take over a name. The delivery workflow must set it
#   CHART_DIR   workload chart (default: tenant/chart in this monorepo, the only source of truth)
#   CHART_REF   if set, clone CHART_REPO at this git ref and use its tenant/chart instead
#   GITOPS_DIR  GitOps repo (default: stonekey/gitops)
#   PROVIDERS   space-separated providers to render (default: all in the inventory)
#   TARGETS_DIR target overlays, <target>.yaml (default: platform/targets)
#   NO_COMMIT=1 write the tree but don't commit (tests)
#   GITOPS_MODE=monorepo  GITOPS_DIR is a directory inside a larger repo (CI renders into deploy/):
#               never git-init it and never commit; the calling workflow commits and pushes
# Requires: helm, yq (v4), git
set -euo pipefail
shopt -s nullglob

infra="$(cd "$(dirname "$0")/../.." && pwd)"
root="$infra"   # monorepo root; provenance paths inside it are recorded relative to it
svc="$(cd "${1:?usage: $0 <service-dir>}" && pwd)"
GITOPS_DIR="${GITOPS_DIR:-$infra/build/gitops}"
INVENTORY="${INVENTORY:-$infra/platform/inventory/clusters.yaml}"
REGIONS="${REGIONS:-$infra/platform/inventory/regions.yaml}"
TARGETS_DIR="${TARGETS_DIR:-$infra/platform/targets}"
GIT_URL="http://git-server.stonekey-system.svc.cluster.local/gitops"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
# shellcheck source=gitops-init.sh
. "$infra/local/scripts/gitops-init.sh"

die() { echo "error: $*" >&2; exit 1; }
rel() { local p="$1"; echo "${p#"$root/"}"; }

# --- Service identity --------------------------------------------------------
catalog="$svc/catalog-info.yaml"
[ -f "$catalog" ] || die "$catalog not found"
name="$(yq 'select(.kind == "Component") | .metadata.name // ""' "$catalog")"
repository="${REPOSITORY:-$(yq 'select(.kind == "Component") | .metadata.annotations."stonekey.xyz/repository" // ""' "$catalog")}"
[ -n "$name" ] && [ -n "$repository" ] || die "$catalog needs metadata.name and the stonekey.xyz/repository annotation (<org>/<repo>)"
# A Kubernetes Service name. "--" separates the parts of Argo CD application names.
[[ "$name" =~ ^[a-z][a-z0-9]*(-[a-z0-9]+)*$ ]] && [ "${#name}" -le 53 ] \
  || die "service name '$name' must start with a letter, with only letters, digits and single dashes, at most 53 characters"
# Namespace <org>--<repo>. Neither part may contain "--", so two repositories never share one,
# and no platform namespace looks like it.
repository="$(tr '[:upper:]' '[:lower:]' <<<"$repository")"
id="${REPOSITORY_ID:-}"; [[ "$id" =~ ^[0-9]*$ ]] || die "REPOSITORY_ID '$id' must be a number"
if [ -n "$id" ]; then
  for t in "$GITOPS_DIR"/clusters/*/_hub/tenants/*.yaml; do
    grep -qxF "    stonekey.xyz/repository-id: \"$id\"" "$t" || continue
    first="$(basename "$t" .yaml)"; first="${first/--//}"
    [ "$first" = "$repository" ] || echo "note: $repository was deployed as $first and keeps that name (repository ID $id)" >&2
    repository="$first"; break
  done
fi
ns="${repository/\//--}"
[[ "$repository" =~ ^[a-z0-9]+(-[a-z0-9]+)*/[a-z0-9]+(-[a-z0-9]+)*$ ]] && [ "${#ns}" -le 63 ] \
  || die "repository '$repository' must be <org>/<repo>, only letters, digits and single dashes, at most 62 characters"
for t in "$GITOPS_DIR"/clusters/*/_hub/tenants/"$ns".yaml; do
  owner="$(sed -n 's/^    stonekey.xyz\/repository-id: "\(.*\)"$/\1/p' "$t")"
  [ -z "$owner" ] || [ "$owner" = "$id" ] || die "$repository belongs to repository ID $owner, not '$id'"
done

# --- Chart (one source of truth) ------------------------------------------------
if [ -n "${CHART_REF:-}" ]; then
  repo="${CHART_REPO:-https://github.com/0xste/stonekey.git}"
  git -c advice.detachedHead=false clone -q --depth 1 --branch "$CHART_REF" "$repo" "$work/charts"
  chart="$work/charts/tenant/chart"; chart_src="$repo@$CHART_REF"
else
  chart="$(cd "${CHART_DIR:-$infra/tenant/chart}" && pwd)"; chart_src="$(rel "$chart")"
fi
[ -f "$chart/Chart.yaml" ] || die "no chart at $chart"
chart_version="$(yq '.version' "$chart/Chart.yaml")"
chart_commit="$(git -C "$chart" rev-parse --short HEAD 2>/dev/null || echo unknown)"
chart_dirty="$([ -z "$(git -C "$chart" status --porcelain -- . 2>/dev/null)" ] || echo "+dirty")"

# Target overlays are platform-owned (platform/targets/<target>.yaml), not part of the chart.
target_file() { echo "$TARGETS_DIR/$1.yaml"; }

# --- Claims: tenants may only submit the platform's own claim APIs, at a served version ------------
# Anything else would run on the hub, next to the platform's credentials.
claim_apis="$(yq -N '.spec.group as $g | .spec.names.kind as $k | .spec.versions[] | select(.served) | $g + "/" + .name + " " + $k' "$infra"/tenant/apis/*/definition.yaml)"
[ -n "$claim_apis" ] || die "no claim APIs in tenant/apis/"

# --- Regions: every workload cluster's logical region must exist and map to its provider ---------
while read -r c p r; do
  [ "$(R="$r" yq '.regions | has(strenv(R))' "$REGIONS")" = true ] \
    || die "inventory: cluster $c is in unknown region '$r' (registry: $(yq '.regions | keys | join(" ")' "$REGIONS"))"
  [ -n "$(R="$r" P="$p" yq '.regions[strenv(R)].providers[strenv(P)] // ""' "$REGIONS")" ] \
    || die "inventory: region '$r' has no mapping for provider '$p' (cluster $c); add regions.$r.providers.$p"
done < <(yq '.clusters[] | select((.role // "workload") == "workload") | .cluster + " " + .provider + " " + .region' "$INVENTORY")

# --- Inventory: "<provider> <env> <region> <cluster> <target> <storage>" per cluster that takes this service ---
# Every cluster takes every repository, unless it has a tenants list.
# storage defaults by provider: eks -> s3, gke -> gcs, rke2 -> s3-compatible (kind sets it explicitly).
RP="$repository" yq '.clusters[] | select((.role // "workload") == "workload" and ((has("tenants") | not) or (.tenants | any_c(. == strenv(RP)))))
  | .provider + " " + .env + " " + .region + " " + .cluster + " " + .target + " "
    + (.storage // ({"eks": "s3", "gke": "gcs", "rke2": "s3-compatible"}[.provider]) // "s3")' "$INVENTORY" >"$work/inventory"
providers="${PROVIDERS:-$(yq '.clusters[].provider' "$INVENTORY" | sort -u | tr '\n' ' ')}"
envs="$(yq '.environments | keys | .[]' "$REGIONS")"

# --- Plan (fails before writing anything) -------------------------------------
for dir in "$svc"/deploy/env/*/; do
  env="$(basename "$dir")"
  grep -qx "$env" <<<"$envs" || die "deploy/env/$env: unknown environment (registry: $(echo $envs))"
done

merged_values() {  # base + env values, merged (yq deep merge; lists replace)
  local files=()
  for f in "$svc/deploy/base/values.yaml" "$svc/deploy/env/$1/values.yaml"; do [ -f "$f" ] && files+=("$f"); done
  if [ "${#files[@]}" -eq 0 ]; then echo '{}'; else yq ea '. as $i ireduce ({}; . * $i)' "${files[@]}"; fi
}

: >"$work/plan"
for env in $envs; do
  env_regions="$(E="$env" yq '.environments[strenv(E)].regions[]' "$REGIONS")"
  for r in $env_regions; do
    [ "$(R="$r" yq '.regions | has(strenv(R))' "$REGIONS")" = true ] || die "registry: environment $env lists unknown region '$r'"
  done
  values="$(merged_values "$env")"
  requested="$(echo "$values" | yq '(.placement.regions // ["global"])[]')"
  unlock="$(echo "$values" | yq '.placement.regionalUnlock // ""')"
  if [ "$requested" = "global" ]; then
    placed="$env_regions"; mode=global
  else
    grep -qx global <<<"$requested" && die "$env: placement.regions mixes 'global' with explicit regions"
    [ -n "$unlock" ] || die "$env: placement.regions=[$(echo $requested | tr ' ' ',')] needs placement.regionalUnlock: \"<reason>\" (global is the default)"
    for r in $requested; do
      grep -qx "$r" <<<"$env_regions" || die "$env: region '$r' is not in the registry for $env ($(echo $env_regions))"
    done
    placed="$requested"; mode="regional"
  fi
  for f in "$svc"/deploy/env/"$env"/*/values.yaml "$svc"/deploy/env/"$env"/*/claims; do
    r="$(basename "$(dirname "$f")")"; [ "$(basename "$f")" = claims ] && r="$(basename "$(dirname "$f")")"
    [ "$r" = "$env" ] && continue
    grep -qx "$r" <<<"$placed" || die "deploy/env/$env/$r: overrides for a region this service isn't placed in ($(echo $placed))"
  done
  for f in "$svc"/deploy/env/"$env"/*/values.yaml; do
    [ "$(yq '.placement // "none"' "$f")" = none ] || die "$(rel "$f"): placement can only be set in base or env values"
  done
  for region in $placed; do
    # Checked against every provider in the inventory, not only the ones rendered now, so
    # PROVIDERS=kind still fails on a region nothing can host but skips envs only real providers host (beta).
    awk -v k="$env $region" '$2" "$3 == k { f=1 } END { exit !f }' "$work/inventory" \
      || die "$env/$region: no cluster in any provider hosts $repository (see tenants in the inventory)"
    for p in $providers; do
      line="$(awk -v k="$p $env $region" '$1" "$2" "$3 == k { print; exit }' "$work/inventory")"
      if [ -n "$line" ]; then
        echo "$line $mode $(echo $placed | tr ' ' ',') $(printf %s "$unlock" | base64 | tr -d '\n')" >>"$work/plan"
      else
        echo "note: $p: no $p cluster in $env/$region hosts $repository" >&2
      fi
    done
  done
done
[ -s "$work/plan" ] || die "nothing to render"

claim_names() { yq -N '.kind + " " + .metadata.labels."stonekey.xyz/logical-name"' "$1" | sort; } # <hub claim file>

# --- Render ------------------------------------------------------------------
while read -r provider env region cluster target storage mode placed unlock_b64; do
  unlock="$(printf %s "$unlock_b64" | base64 -d 2>/dev/null || true)"
  tf="$(target_file "$target")"
  [ -f "$tf" ] || die "target '$target' (cluster $cluster): $tf not found"

  # Platform identity: last layer, so a tenant can't spoof where it's running. fullnameOverride
  # pins every object name (and so hostnames <service>.<ns>.<region>.<domain>) to the catalog name.
  identity="$work/identity-$cluster.yaml"
  domain="$(E="$env" PR="$provider" yq '.environments[strenv(E)].domain[strenv(PR)] // ""' "$REGIONS")"
  # global.region(s) are logical; global.providerRegion is where this cluster really runs.
  preg="$(R="$region" PR="$provider" yq '.regions[strenv(R)].providers[strenv(PR)]' "$REGIONS")"
  N="$name" P="$placed" E="$env" R="$region" PRR="$preg" M="$mode" U="$unlock" D="$domain" yq -n '
    .fullnameOverride = strenv(N) | .global.env = strenv(E) | .global.region = strenv(R) | .global.placementMode = strenv(M)
    | .global.providerRegion = strenv(PRR)
    | .global.regions = (strenv(P) | split(",")) | .global.regionalUnlock = strenv(U)
    | .global.domain = strenv(D)' >"$identity"
  # The regional ingress address belongs to the cluster, not the target: inventory dnsTarget.
  dt="$(C="$cluster" yq '.clusters[] | select(.cluster == strenv(C)) | .dnsTarget // ""' "$INVENTORY")"
  [ -z "$dt" ] || DT="$dt" yq -i '.dns.target = strenv(DT)' "$identity"
  # Geography this region owns for the global hostname (strict by geography, platform/inventory/regions.yaml).
  R="$region" yq -i ea 'select(fi == 0) * {"global": {"geo": {
      "continents": (select(fi == 1) | .regions[strenv(R)].continents // []),
      "default": ((select(fi == 1) | .default) == strenv(R)),
      "failover": (select(fi == 1) | .regions[strenv(R)].failover // [])}}} | select(fi == 0)' "$identity" "$REGIONS"

  layers=("$tf")
  for f in "$svc/deploy/base/values.yaml" "$svc/deploy/env/$env/values.yaml" "$svc/deploy/env/$env/$region/values.yaml"; do
    [ -f "$f" ] && layers+=("$f")
  done
  layers+=("$identity")

  out="$work/out/clusters/$provider/$env/$region/$cluster/$repository/$name"
  mkdir -p "$out"
  args=(); for f in "${layers[@]}"; do args+=(-f "$f"); done
  helm template "$name" "$chart" --namespace "$ns" "${args[@]}" >"$out/workload.yaml" \
    || die "helm template failed for $provider/$env/$region/$cluster"

  # Claims go to the hub. One hub holds the XRs of every cluster, so each becomes
  # <cluster>--<logical name>; the logical name, cluster and tenant travel as labels the
  # composition reads. Only the tenant's name and spec are kept: other metadata (annotations,
  # finalizers, owners) could steer Argo CD or Crossplane on the hub. Orders claims before the workload (wave -1).
  for dir in "$svc/deploy/base/claims" "$svc/deploy/env/$env/claims" "$svc/deploy/env/$env/$region/claims"; do
    [ ! -L "$dir" ] || die "$(rel "$dir"): must be a regular folder"
    for c in "$dir"/*.yaml; do
      # A symlink could copy any file this script can read into the GitOps repo.
      { [ -f "$c" ] && [ ! -L "$c" ]; } || die "$(rel "$c"): must be a regular file"
      while IFS= read -r api; do
        grep -qxF -- "$api" <<<"$claim_apis" || die "$(rel "$c"): '$api' is not a claim; allowed: $(paste -sd, - <<<"$claim_apis")"
      done < <(yq -N '.apiVersion + " " + .kind' "$c")
      mkdir -p "$out/claims"; cp "$c" "$out/claims/$(basename "$c")"
    done
  done
  for c in "$out"/claims/*.yaml; do
    NS="$ns" C="$cluster" PR="$provider" ST="$storage" yq -i '
      explode(.) | {"apiVersion": .apiVersion, "kind": .kind, "metadata": {"name": .metadata.name}, "spec": .spec // {}}
      | .metadata.labels."stonekey.xyz/logical-name" = .metadata.name
      | .metadata.labels."stonekey.xyz/cluster" = strenv(C)
      | .metadata.labels."stonekey.xyz/tenant" = strenv(NS)
      | .metadata.labels."stonekey.xyz/provider" = strenv(PR)
      | .metadata.labels."stonekey.xyz/storage" = strenv(ST)
      | .spec.crossplane = {"compositionSelector": {"matchLabels": {"stonekey.xyz/storage": strenv(ST)}}}
      | .metadata.name = strenv(C) + "--" + .metadata.name
      | .metadata.namespace = strenv(NS)
      | .metadata.annotations."argocd.argoproj.io/sync-wave" = "-1"' "$c"
    while read -r xr; do
      [[ "${xr#"$cluster--"}" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$ ]] \
        || die "$(basename "$c"): claim name '${xr#"$cluster--"}' must be letters, digits, dashes and dots"
      [ "${#xr}" -le 63 ] || die "$(basename "$c"): hub name '$xr' is ${#xr} characters (max 63); shorten the claim name"
    done < <(yq '.metadata.name' "$c" | grep -v '^---$')
  done
  twice="$(for c in "$out"/claims/*.yaml; do claim_names "$c"; done | sort | uniq -d)"
  [ -z "$twice" ] || die "more than one claim is named: $(paste -sd, - <<<"$twice")"
  # Services in one repository share a namespace, so a shared claim name would be one shared bucket.
  for other in "$GITOPS_DIR/clusters/$provider/$env/$region/$cluster/$repository"/*/claims/*.yaml; do
    owner="$(basename "$(dirname "$(dirname "$other")")")"; [ "$owner" != "$name" ] || continue
    taken="$(comm -12 <(claim_names "$other") <(for c in "$out"/claims/*.yaml; do claim_names "$c"; done | sort))"
    [ -z "$taken" ] || die "$taken already belongs to service $owner; services in one repository need different claim names"
  done

  {
    echo "service:   $name"
    echo "repository: $repository"
    echo "namespace: $ns"
    echo "cluster:   $provider/$env/$region/$cluster (target: $target, storage: $storage, $provider region: $preg)"
    echo "placement: $mode [$placed]${unlock:+ (regional unlock: $unlock)}"
    echo "chart:     workload $chart_version @ $chart_commit$chart_dirty ($chart_src)"
    echo "values (lowest to highest precedence):"
    for f in "${layers[@]}"; do
      case "$f" in "$work"/*) echo "  - <platform identity: global.env/region/regions>" ;; *) echo "  - $(rel "$f")" ;; esac
    done
  } >"$out/RENDER_INFO"

  # Tenancy on the workload cluster: the Namespace only (restricted Pod Security). Its AppProject
  # lives on the hub, where Argo CD runs. Generated here because nobody else writes to the repo.
  tdir="$work/out/clusters/$provider/$env/$region/$cluster/_cluster/tenants"
  mkdir -p "$tdir"
  cat >"$tdir/$ns.yaml" <<EOF
# Generated by stonekey-render.sh. Namespace $ns on $cluster.
apiVersion: v1
kind: Namespace
metadata:
  name: $ns
  labels:
    stonekey.xyz/tenant: "$ns"
    stonekey.xyz/gateway-access: "true"
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/warn: restricted
EOF
  echo "rendered $provider/$env/$region/$cluster/$repository/$name ($target, $mode)"
done <"$work/plan"

# --- Hub tenancy, per rendered provider: Namespace for the tenant's XRs + its AppProjects --------
# <namespace>         workloads: the tenant namespace on every workload cluster of this provider that hosts
#                     it (inventory), so a later placement change needs no edit. Never the hub.
# <namespace>.claims  the tenant namespace on the hub, and only the platform's claim APIs. A namespace
#                     can't contain a dot, so this can't clash with another tenant's project.
# The finalizer keeps a project until its Applications are gone; without it they can't be deleted.
dest() { # <provider> <cluster>  -> AppProject destination for a workload cluster
  case "$1" in
    kind)  echo "    - { server: https://$2-control-plane:6443, namespace: $ns }" ;;
    *)     echo "    - { name: $2, namespace: $ns }" ;;
  esac
}
for p in $(awk '{print $1}' "$work/plan" | sort -u); do
  hdir="$work/out/clusters/$p/_hub/tenants"; mkdir -p "$hdir"
  {
    cat <<EOF
# Generated by stonekey-render.sh. Tenancy for namespace $ns on the $p hub.
apiVersion: v1
kind: Namespace
metadata:
  name: $ns
  labels:
    stonekey.xyz/tenant: "$ns"
    stonekey.xyz/repository-id: "$id"
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: $ns
  namespace: argocd
  finalizers: [resources-finalizer.argocd.argoproj.io]
  labels:
    stonekey.xyz/tenant: "$ns"
spec:
  description: Stonekey tenant $ns (generated; only its own namespace, no cluster-scoped resources)
  sourceRepos: [$GIT_URL]
  destinations:
EOF
    awk -v p="$p" '$1 == p {print $4}' "$work/inventory" | sort -u | while read -r c; do dest "$p" "$c"; done
    cat <<EOF
  clusterResourceWhitelist: []
  # Platform-owned, even inside the tenant namespace.
  namespaceResourceBlacklist:
    - { group: "", kind: ResourceQuota }
    - { group: "", kind: LimitRange }
    - { group: networking.k8s.io, kind: NetworkPolicy }
    - { group: rbac.authorization.k8s.io, kind: Role }
    - { group: rbac.authorization.k8s.io, kind: RoleBinding }
---
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: $ns.claims
  namespace: argocd
  finalizers: [resources-finalizer.argocd.argoproj.io]
  labels:
    stonekey.xyz/tenant: "$ns"
spec:
  description: Claims of Stonekey tenant $ns (generated; only the platform's claim APIs, on the hub)
  sourceRepos: [$GIT_URL]
  destinations:
    - { server: https://kubernetes.default.svc, namespace: $ns }
  clusterResourceWhitelist: []
  namespaceResourceWhitelist:
$(awk '{ split($1, api, "/"); print "    - { group: " api[1] ", kind: " $2 " }" }' <<<"$claim_apis" | sort -u)
EOF
  } >"$hdir/$ns.yaml"
done

# --- Write: replace this service's output (rendered providers only), keep tenancy consistent ---
if [ "${GITOPS_MODE:-repo}" = monorepo ]; then mkdir -p "$GITOPS_DIR"
else [ -d "$GITOPS_DIR/.git" ] || GITOPS_DIR="$GITOPS_DIR" init >/dev/null; fi
for p in $providers; do
  for old in "$GITOPS_DIR"/clusters/"$p"/*/*/*/"$repository"/"$name"; do rm -rf "$old"; done
done
cp -R "$work/out/clusters" "$GITOPS_DIR/"
# Drop tenancy for namespaces that no longer have any service on a cluster.
for t in "$GITOPS_DIR"/clusters/*/*/*/*/_cluster/tenants/*.yaml; do
  cdir="$(dirname "$(dirname "$(dirname "$t")")")"; tns="$(basename "$t" .yaml)"
  [ -n "$(ls -A "$cdir/${tns/--//}" 2>/dev/null)" ] || rm -f "$t"
done
# Drop hub tenancy for namespaces with no service left on any cluster of that provider. One with a
# repository ID stays, so nobody else can take the name and whatever data is left under it.
for t in "$GITOPS_DIR"/clusters/*/_hub/tenants/*.yaml; do
  pdir="$(dirname "$(dirname "$(dirname "$t")")")"; tns="$(basename "$t" .yaml)"
  left=("$pdir"/*/*/*/"${tns/--//}"/*)
  [ "${#left[@]}" -gt 0 ] || grep -q '^    stonekey.xyz/repository-id: "[0-9]' "$t" || rm -f "$t"
done
find "$GITOPS_DIR/clusters" -type d -empty -delete 2>/dev/null || true

if [ -z "${NO_COMMIT:-}" ] && [ "${GITOPS_MODE:-repo}" != monorepo ]; then
  commit_as_bot "$GITOPS_DIR" "render $repository/$name (workload $chart_version @ $chart_commit$chart_dirty)"
fi
