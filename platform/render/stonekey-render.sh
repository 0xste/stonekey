#!/usr/bin/env bash
# Render a tenant's service for every cluster it runs on, and commit the result to the GitOps repo.
# Tenant repos call it through a thin wrapper (tenant/example-service/scripts/render.sh).
#
#   stonekey-render.sh <service-dir>
#
# Reads from <service-dir>; everything under deploy/ is optional:
#   catalog-info.yaml                    service name and repository
#   deploy/base/                         values.yaml and claims/*.yaml for every environment
#   deploy/env/<env>/                    the same, for one environment
#   deploy/env/<env>/<region>/           the same, for one region the service is placed in
# Later wins: chart defaults, target overlay, base, env, region, then what the platform sets (global.*).
# A claim file replaces one with the same name.
#
# Writes under clusters/<provider>/, replacing all of this service's previous output:
#   <env>/<region>/<cluster>/<org>/<repo>/<service>/          the workload, for that cluster
#   <env>/<region>/<cluster>/<org>/<repo>/<service>/claims/   its claims, for the hub (hub-claim.yq)
#   <env>/<region>/_buckets/<bucket>.yaml                     the buckets it claims, for the hub. Not under a cluster, so
#                                                             they stay when the service moves to another one
#   <env>/<region>/<cluster>/_cluster/tenants/<org>--<repo>/  the tenant's Namespace on that cluster
# and in clusters/_hub/<hub>/, for each hub that looks after one of those clusters:
#   tenants/<org>--<repo>/                                    its Namespace and Argo CD projects on the hub,
#                                                             and <org>--<repo>/<service>/<env>/: its AWS roles
# Anything invalid fails the whole render before the repo is touched. Exit 3: a LOCK held part of it, the rest is
# written (docs/platform/locks.md).
#
# Placement: docs/platform/geo.md. Delivery and naming: docs/platform/tenant-delivery.md.
#
# Env:
#   REPOSITORY  <org>/<repo> that was really fetched; beats catalog-info.yaml, which a tenant can edit
#   REPOSITORY_ID  the host's ID of that repository. Recorded on first render: a renamed repository keeps
#               its folder, and another repository can't take over a name. The delivery workflow must set it
#   REPO_DIR    root of the tenant's repository, where its CODEOWNERS is (default: <service-dir>)
#   CHART_DIR   use this chart, whatever the service asks for (tests)
#   GITOPS_DIR  GitOps repo (default: build/gitops)
#   SOURCE_SHA  the commit it is rendered from, for RENDER_INFO
#   GITOPS_URL  where the hub reads GITOPS_DIR from (default: the hub's git in the inventory)
#   PROVIDERS   space-separated providers to render (default: all in the inventory)
#   QUOTAS      how much each tenant may ask for (default: platform/inventory/quotas.yaml)
#   TARGETS_DIR target overlays, <target>.yaml (default: platform/targets)
#   NO_COMMIT=1 write the tree but don't commit (tests)
#   GITOPS_MODE=monorepo  GITOPS_DIR is a directory inside a larger repo: never git-init or commit it
set -euo pipefail
shopt -s nullglob

infra="$(cd "$(dirname "$0")/../.." && pwd)"
root="$infra"   # monorepo root; provenance paths inside it are recorded relative to it
svc="$(cd "${1:?usage: $0 <service-dir>}" && pwd)"
repo_dir="$(cd "${REPO_DIR:-$svc}" && pwd)"
GITOPS_DIR="${GITOPS_DIR:-$infra/build/gitops}"
INVENTORY="${INVENTORY:-$infra/platform/inventory/clusters.yaml}"
REGIONS="${REGIONS:-$infra/platform/inventory/regions.yaml}"
QUOTAS="${QUOTAS:-$infra/platform/inventory/quotas.yaml}"
TARGETS_DIR="${TARGETS_DIR:-$infra/platform/targets}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
# shared.sh, and what only clusters on a laptop need.
# shellcheck source=../../local/scripts/gitops-init.sh
. "$infra/local/scripts/gitops-init.sh"

die() { echo "error: $*" >&2; exit 1; }
rel() { local p="$1"; echo "${p#"$root/"}"; }
hub_of() { awk -v c="$1" '$1 == c { print $2 }' "$work/hubs"; } # <cluster>

# Who this is: name, repository, namespace. Refuses a name that belongs to another repository.
read_service() {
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
  source_repository="$repository"   # a signature has the name as GitHub writes it
  repository="$(tr '[:upper:]' '[:lower:]' <<<"$repository")"
  id="${REPOSITORY_ID:-}"; [[ "$id" =~ ^[0-9]*$ ]] || die "REPOSITORY_ID '$id' must be a number"
  if [ -n "$id" ]; then
    for t in "$GITOPS_DIR"/clusters/_hub/*/tenants/*/_tenant.yaml; do
      grep -qxF "    stonekey.xyz/repository-id: \"$id\"" "$t" || continue
      first="$(basename "$(dirname "$t")")"; first="${first/--//}"
      [ "$first" = "$repository" ] || echo "note: $repository was deployed as $first and keeps that name (repository ID $id)" >&2
      repository="$first"; break
    done
  fi
  ns="${repository/\//--}"
  [[ "$repository" =~ ^[a-z0-9]+(-[a-z0-9]+)*/[a-z0-9]+(-[a-z0-9]+)*$ ]] && [ "${#ns}" -le 63 ] \
    || die "repository '$repository' must be <org>/<repo>, only letters, digits and single dashes, at most 62 characters"
  for t in "$GITOPS_DIR"/clusters/_hub/*/tenants/"$ns"/_tenant.yaml; do
    owner="$(sed -n 's/^    stonekey.xyz\/repository-id: "\(.*\)"$/\1/p' "$t")"
    [ -z "$owner" ] || [ "$owner" = "$id" ] || die "$repository belongs to repository ID $owner, not '$id'"
  done
}

# What the platform offers: claim APIs, and the clusters that take this service.
load_platform() {
  # --- Claims: tenants may only submit the platform's own claim APIs, at a served version ------------
  # Anything else would run on the hub, next to the platform's credentials.
  claim_apis="$(yq -N '.spec.group as $g | .spec.names.kind as $k | .spec.versions[] | select(.served) | $g + "/" + .name + " " + $k' "$infra"/claims/*/definition.yaml)"
  [ -n "$claim_apis" ] || die "no claim APIs in claims/"
  # The same, as <group> <kind> <plural>.
  claim_kinds="$(yq -N '.spec.group + " " + .spec.names.kind + " " + .spec.names.plural' "$infra"/claims/*/definition.yaml | sort -u)"

  # --- Inventory checks: every workload cluster has a storage, and a region that maps to its provider ---
  while read -r c p r s; do
    [[ "$s" =~ ^(s3|gcs|s3-compatible)$ ]] || die "inventory: cluster $c needs storage: s3, gcs or s3-compatible"
    [ "$(R="$r" yq '.regions | has(strenv(R))' "$REGIONS")" = true ] \
      || die "inventory: cluster $c is in unknown region '$r' (registry: $(yq '.regions | keys | join(" ")' "$REGIONS"))"
    [ -n "$(R="$r" P="$p" yq '.regions[strenv(R)].providers[strenv(P)] // ""' "$REGIONS")" ] \
      || die "inventory: region '$r' has no mapping for provider '$p' (cluster $c); add regions.$r.providers.$p"
  done < <(yq '.clusters[] | select((.role // "workload") == "workload") | .cluster + " " + .provider + " " + .region + " " + (.storage // "none")' "$INVENTORY")

  # Every cluster names its hub. A region's buckets belong to no cluster, so all clusters of a provider in one environment
  # have the same hub, or two hubs would manage the same bucket.
  yq '.clusters[] | select((.role // "workload") == "workload") | .cluster + " " + (.hub // "none")' "$INVENTORY" >"$work/hubs"
  hubs="$(yq '.clusters[] | select(.role == "mgmt" and .git) | .cluster' "$INVENTORY")"
  while read -r c h; do grep -qxF -- "$h" <<<"$hubs" || die "inventory: cluster $c needs hub: a cluster with role: mgmt and git"; done <"$work/hubs"
  bad="$(yq '.clusters[] | select((.role // "workload") == "workload") | .provider + "/" + .env + " " + .hub' "$INVENTORY" | sort -u | cut -d' ' -f1 | uniq -d | paste -sd, -)"
  [ -z "$bad" ] || die "inventory: the clusters of $bad need the same hub"

  # A ServiceAccount is the same Google identity on every cluster of a project, so a project shared by
  # two environments would let a service in one use its bucket in the other.
  bad="$(yq '.clusters[] | select(.storage == "gcs" and ((.project.id and .project.number) | not)) | .cluster' "$INVENTORY" | paste -sd, -)"
  [ -z "$bad" ] || die "inventory: cluster $bad needs project: { id, number }, for access to Google storage"
  bad="$(yq '.clusters[] | select(.project) | .project.id + " " + .env' "$INVENTORY" | sort -u | cut -d' ' -f1 | uniq -d | paste -sd, -)"
  [ -z "$bad" ] || die "inventory: project $bad is used by more than one environment"

  # --- Inventory: "<provider> <env> <region> <cluster> <target> <storage>" per cluster that takes this service ---
  # Every cluster takes every repository, unless it has a tenants list.
  RP="$repository" yq '.clusters[] | select((.role // "workload") == "workload" and ((has("tenants") | not) or (.tenants | any_c(. == strenv(RP)))))
    | .provider + " " + .env + " " + .region + " " + .cluster + " " + .target + " " + .storage' "$INVENTORY" >"$work/inventory"
  providers="${PROVIDERS:-$(yq '.clusters[] | select((.role // "workload") == "workload") | .provider' "$INVENTORY" | sort -u | tr '\n' ' ')}"
  envs="$(yq '.environments | keys | .[]' "$REGIONS")"
}

merged_values() {  # base + env values, merged (yq deep merge; lists replace)
  local files=()
  for f in "$svc/deploy/base/values.yaml" "$svc/deploy/env/$1/values.yaml"; do [ -f "$f" ] && files+=("$f"); done
  if [ "${#files[@]}" -eq 0 ]; then echo '{}'; else yq ea '. as $i ireduce ({}; . * $i)' "${files[@]}"; fi
}

# Where the service runs (docs/platform/where-a-service-runs.md): the providers it lists, in $may_providers, and the environments it has
# a folder for, in $may_envs. A folder with an empty values.yaml is enough.
# shortcut: without a list it runs everywhere, until every service has one. Then make it mandatory.
where_it_runs() {
  local base="$svc/deploy/base/values.yaml" f known e p
  known="$(yq '.clusters[] | select((.role // "workload") == "workload") | .provider' "$INVENTORY" | sort -u)"
  for f in "$svc"/deploy/env/*/values.yaml "$svc"/deploy/env/*/*/values.yaml; do
    [ "$(yq '.placement | has("providers")' "$f" 2>/dev/null)" != true ] || die "$(rel "$f"): providers can only be listed in deploy/base/values.yaml"
  done
  may_providers="$known" may_envs="$envs"
  [ -f "$base" ] && [ "$(yq '.placement | has("providers")' "$base" 2>/dev/null)" = true ] || return 0
  may_providers="$(yq '(.placement.providers // [])[]' "$base")"
  [ -n "$may_providers" ] || die "placement.providers is empty. Use \"*\", or some of: $(echo $known)"
  may_envs="$(for e in $envs; do [ ! -d "$svc/deploy/env/$e" ] || echo "$e"; done)"
  [ -n "$may_envs" ] || die "no environment to run in. Add deploy/env/<environment>/values.yaml, which may be empty, for some of: $(echo $envs)"
  ! grep -qx production <<<"$may_envs" || grep -qx acceptance <<<"$may_envs" || ! grep -qx acceptance <<<"$envs" ||
    die "deploy/env/production needs deploy/env/acceptance too, a version has to be healthy there first"
  if grep -qxF '*' <<<"$may_providers"; then may_providers="$known"; return 0; fi
  while IFS= read -r p; do grep -qxF -- "$p" <<<"$known" || die "placement.providers: '$p' isn't one of: $(echo $known)"; done <<<"$may_providers"
  grep -qx kind <<<"$may_providers" || die "placement.providers: kind has to be one of them, so the service can be tried on a laptop"
  for e in $may_envs; do
    awk -v e="$e" 'NR == FNR { may[$1]; next } $2 == e && $1 in may { f=1 } END { exit !f }' <(echo "$may_providers") "$work/inventory" \
      || die "$e: no cluster of $(echo $may_providers) hosts $repository"
    for p in $may_providers; do
      awk -v p="$p" -v e="$e" '$1 == p && $2 == e { f=1 } END { exit !f }' "$work/inventory" || echo "skipped: $name, $e: there is no $p cluster" >&2
    done
  done
}

# One line per cluster to render, in $work/plan. Every placement mistake fails here.
make_plan() {
  local p wanted=""
  where_it_runs
  for p in $providers; do ! grep -qxF -- "$p" <<<"$may_providers" || wanted="$wanted $p"; done; providers="$wanted"
  for dir in "$svc"/deploy/env/*/; do
    env="$(basename "$dir")"
    grep -qx "$env" <<<"$envs" || die "deploy/env/$env: unknown environment (registry: $(echo $envs))"
  done

  : >"$work/plan"
  for env in $envs; do
    grep -qx "$env" <<<"$may_envs" || continue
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
  [ -n "$providers" ] || { echo "note: $name doesn't list ${PROVIDERS:-}, nothing to render" >&2; exit 0; }
  [ -s "$work/plan" ] || die "nothing to render"
}

# --- Per cluster: these use the variables of the loop at the end ---

# The chart the service asks for (chart: in its values). Approved is what has a folder in charts/, in its version there or the one
# before, which is the newest tag <chart>-v<version>.*.
pick_chart() {
  local f v want="" now tag=""; chart_name=workload
  for f in "$svc/deploy/base/values.yaml" "$svc/deploy/env/$env/values.yaml" "$svc/deploy/env/$env/$region/values.yaml"; do
    [ -f "$f" ] || continue
    case "$(yq '.chart | tag' "$f")" in '!!map' | '!!null') ;; *) die "${f#"$svc/"}: chart must be { name: workload, version: \"0.2\" }" ;; esac
    v="$(yq '.chart.name // ""' "$f")"
    [ -z "$v" ] || chart_name="$v"
    v="$(yq '.chart.version // ""' "$f")"; [ -z "$v" ] || want="$v"
  done
  # Before it is used in a path.
  [[ "$chart_name" =~ ^[a-z][a-z0-9-]*$ ]] && [ -f "$infra/charts/$chart_name/Chart.yaml" ] \
    || die "chart '$chart_name' isn't approved. Use one of: $(cd "$infra/charts" && echo *)"
  chart="$(cd "${CHART_DIR:-$infra/charts/$chart_name}" && pwd)"; chart_src="$(rel "$chart")"
  now="$(yq .version "$infra/charts/$chart_name/Chart.yaml")"; now="${now%.*}"
  if [ -n "$want" ] && [ "$want" != "$now" ]; then
    tag="$(git -C "$infra" tag -l "$chart_name-v*" --sort=-v:refname 2>/dev/null | awk -v now="$chart_name-v$now." 'index($0, now) != 1 && !n++')"
    v="${tag#"$chart_name-v"}"; v="${v%.*}"
    [ -n "$tag" ] && [ "$want" = "$v" ] || die "chart $chart_name \"$want\" isn't supported. Use \"$now\"${tag:+, or \"$v\" for now}"
    chart="$work/charts/$tag/charts/$chart_name"; chart_src="tag $tag"
    [ -d "$chart" ] || { mkdir -p "$work/charts/$tag"; git -C "$infra" archive "$tag" "charts/$chart_name" | tar -x -C "$work/charts/$tag"; }
  fi
  chart_version="$(yq .version "$chart/Chart.yaml")"
}

platform_identity() {
  # Platform identity: last layer, so a tenant can't spoof where it's running. fullnameOverride
  # pins every object name (and so hostnames <service>.<ns>.<region>.<domain>) to the catalog name. The
  # ServiceAccount too: it is the service's identity, and services in one repository share a namespace.
  identity="$work/identity-$cluster.yaml"
  domain="$(E="$env" PR="$provider" yq '.environments[strenv(E)].domain[strenv(PR)] // ""' "$REGIONS")"
  # global.region(s) are logical; global.providerRegion is where this cluster really runs.
  preg="$(R="$region" PR="$provider" yq '.regions[strenv(R)].providers[strenv(PR)]' "$REGIONS")"
  # The registry comes from the target, or else the chart.
  registry="$(yq '.global.imageRegistry // ""' "$tf")"
  [ -n "$registry" ] || registry="$(yq '.global.imageRegistry // ""' "$chart/values.yaml")"
  # Without this machine's own images, as on GitHub, a KIND cluster gets what our build put in GitHub's registry.
  [ "$provider" != kind ] || [ -s "$SIGNING_DIR/cosign.pub" ] || registry="ghcr.io/$(tr '[:upper:]' '[:lower:]' <<<"${PLATFORM_REPO%%/*}")"
  # The regional ingress address belongs to the cluster, not the target: inventory dnsTarget.
  dt="$(C="$cluster" yq '.clusters[] | select(.cluster == strenv(C)) | .dnsTarget // ""' "$INVENTORY")"
  N="$name" P="$placed" E="$env" R="$region" PRR="$preg" M="$mode" U="$unlock" D="$domain" IR="$registry" DT="$dt" yq -n '
    .fullnameOverride = strenv(N) | .serviceAccount.create = true | .serviceAccount.name = strenv(N) | .global.env = strenv(E) | .global.region = strenv(R) | .global.placementMode = strenv(M)
    | .global.providerRegion = strenv(PRR) | .global.imageRegistry = strenv(IR) | .dns.target = strenv(DT)
    | .global.regions = (strenv(P) | split(",")) | .global.regionalUnlock = strenv(U)
    | .global.domain = strenv(D) | .global.secrets = []' >"$identity"
  # Its secret claims, which the chart mounts.
  for c in "$out"/claims/*.yaml; do yq -N 'select(.kind == "Secret") | .metadata.labels."stonekey.xyz/logical-name"' "$c" | grep . || true; done |
    while read -r c; do S="$c" yq -i '.global.secrets += [strenv(S)]' "$identity"; done
  # Geography this region owns for the global hostname (strict by geography, platform/inventory/regions.yaml).
  R="$region" yq -i ea 'select(fi == 0) * {"global": {"geo": {
      "continents": (select(fi == 1) | .regions[strenv(R)].continents // []),
      "default": ((select(fi == 1) | .default) == strenv(R)),
      "failover": (select(fi == 1) | .regions[strenv(R)].failover // [])}}} | select(fi == 0)' "$identity" "$REGIONS"
}

render_workload() {
  layers=("$tf")
  for f in "$svc/deploy/base/values.yaml" "$svc/deploy/env/$env/values.yaml" "$svc/deploy/env/$env/$region/values.yaml"; do
    [ -f "$f" ] && layers+=("$f")
  done
  layers+=("$identity")

  args=(); for f in "${layers[@]}"; do args+=(-f "$f"); done
  helm template "$name" "$chart" --namespace "$ns" "${args[@]}" >"$out/workload.yaml" \
    || die "helm template failed for $provider/$env/$region/$cluster"
  # Kubernetes never lets a Deployment's selector change, so Argo CD would fail on every cluster, one after another. A chart did this once.
  local was="$GITOPS_DIR/clusters/$provider/$env/$region/$cluster/$repository/$name/workload.yaml" changed
  [ -f "$was" ] || return 0
  changed="$(yq ea -N '[select(.kind == "Deployment")] | group_by(.metadata.name) | .[] | select(length == 2)
    | select((.[0].spec.selector | sort_keys(..) | to_json(0)) != (.[1].spec.selector | sort_keys(..) | to_json(0))) | .[0].metadata.name' "$was" "$out/workload.yaml")"
  [ -z "$changed" ] || die "$cluster: the chart changes the selector of Deployment $changed, which Kubernetes refuses. Put the old labels back in the chart"
}

# What the workloads in a file ask for at most: <pods> <millicores> <bytes>. Counts what a service can grow to, and with "update" the
# extra copies that are there while it is updated.
asks() { # <workload file> [update]
  local most; most="$(yq -N 'select(.kind == "HorizontalPodAutoscaler") | .spec.maxReplicas' "$1" | head -1)"
  yq -N 'select(.kind == "Deployment") | [.spec.replicas // 1, .spec.strategy.rollingUpdate.maxSurge // "25%",
      ([.spec.template.spec.containers[].resources.requests.cpu // 0] | join("+")),
      ([.spec.template.spec.containers[].resources.requests.memory // 0] | join("+"))] | join(" ")' "$1" |
    awk -v most="$most" -v update="${2:-}" '
      BEGIN { split("m k M G T Ki Mi Gi Ti", u); split("0.001 1e3 1e6 1e9 1e12 1024 1048576 1073741824 1099511627776", f); for (i in u) by[u[i]] = f[i] }
      function amount(list, parts, n, i, sum, unit) {
        n = split(list, parts, "+")
        for (i = 1; i <= n; i++) {
          if (parts[i] !~ /^[0-9]+(\.[0-9]+)?(m|k|M|G|T|Ki|Mi|Gi|Ti)?$/) { print "cannot read " parts[i] >"/dev/stderr"; bad = 1; exit 1 }
          unit = parts[i]; gsub(/[0-9.]/, "", unit); sum += (parts[i] + 0) * (unit == "" ? 1 : by[unit])
        }
        return sum
      }
      { copies = (most != "" ? most : $1); extra = $2 + 0; if ($2 ~ /%/) { extra = copies * extra / 100; if (extra > int(extra)) extra = int(extra) + 1 }
        if (update != "") copies += extra
        pods += copies; cpu += copies * amount($3) * 1000; memory += copies * amount($4) }
      END { if (!bad) printf "%d %.0f %.0f\n", pods, cpu, memory }'
}

# What this tenant may ask for in this environment: <cpu> <memory> <pods> (platform/inventory/quotas.yaml).
read_quota() {
  local own
  own="$(REPO="$repository" E="$env" yq -o=json -I0 '.tenants[strenv(REPO)][strenv(E)] // {}' "$QUOTAS")"
  [ "$own" = "{}" ] || [ -n "$(yq '.reason // ""' <<<"$own")" ] || die "$repository: more quota in $env needs a reason ($(rel "$QUOTAS"))"
  read -r quota_cpu quota_memory quota_pods < <(OWN="$own" E="$env" yq '.environments[strenv(E)] * env(OWN) | [.cpu, .memory, .pods] | join(" ")' "$QUOTAS") || true
  [[ "$quota_cpu" =~ ^[0-9]+$ && "$quota_memory" =~ ^[0-9]+Gi$ && "$quota_pods" =~ ^[0-9]+$ ]] \
    || die "$(rel "$QUOTAS"): $repository in $env needs cpu and pods as whole numbers, and memory like 16Gi"
}

# All services of the tenant on this cluster, with this one as it will be. Fails here, so a team hears it before a deploy.
check_quota() {
  local pods cpu memory p c m other what=""
  read_quota
  read -r pods cpu memory < <(asks "$out/workload.yaml" update) || die "$cluster: can't read what $name requests (cpu like 500m, memory like 512Mi)"
  for other in "$GITOPS_DIR/clusters/$provider/$env/$region/$cluster/$repository"/*/workload.yaml; do
    [ "$(basename "$(dirname "$other")")" != "$name" ] || continue
    read -r p c m < <(asks "$other") || die "$cluster: can't read what $(rel "$other") requests"
    pods=$((pods + p)); cpu=$((cpu + c)); memory=$((memory + m))
  done
  [ "$pods" -le "$quota_pods" ] || what="$what, $pods pods, and may have $quota_pods"
  [ "$cpu" -le $((quota_cpu * 1000)) ] || what="$what, $(awk -v c="$cpu" 'BEGIN { print c / 1000 }') CPUs, and may have $quota_cpu"
  [ "$memory" -le $((${quota_memory%Gi} * 1073741824)) ] || what="$what, $(awk -v m="$memory" 'BEGIN { printf "%.1f", m / 1073741824 }')Gi of memory, and may have $quota_memory"
  [ -z "$what" ] || die "$cluster: with this, the services of $repository can ask for ${what#, }. Lower the copies or requests, or ask for more in platform/inventory/quotas.yaml"
}

claim_names() { yq -N '.kind + " " + .metadata.labels."stonekey.xyz/logical-name"' "$1" | sort; } # <hub claim file>

add_claims() {
  # Claims go to the hub, before the workload (hub-claim.yq).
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
    NS="$ns" C="$cluster" PR="$provider" ST="$storage" SVC="$name" yq -i --from-file "$infra/platform/render/hub-claim.yq" "$c"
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
}

# The buckets themselves, apart from the claims that use them (docs/platform/moving-buckets.md). The first line says whose
# it is: it finds the file again, so a bucket keeps its name even if the way we make names changes.
stored_buckets() {
  local path="clusters/$provider/$env/$region/_buckets" c logical mark id
  for c in "$out"/claims/*.yaml; do
    for logical in $(yq -N 'select(.kind == "Bucket") | .metadata.labels."stonekey.xyz/logical-name"' "$c"); do
      mark="# Bucket $logical of $ns/$name"
      id="$(basename "$(grep -lxF -- "$mark" /dev/null "$GITOPS_DIR/$path"/*.yaml | head -1)" .yaml)"
      [ -n "$id" ] || id="$(bucket_id "$provider" "$env" "$region" "$ns" "$logical")"
      mkdir -p "$work/out/$path"
      { echo "$mark"; echo "# Generated by stonekey-render.sh. Removing it deletes the bucket, if it is empty."
        L="$logical" ID="$id" E="$env" R="$region" PR="$preg" yq -N --from-file "$infra/platform/render/stored-bucket.yq" "$c"
      } >"$work/out/$path/$id.yaml"
    done
  done
}

# What was deployed, and from what. Without .yaml in its name, or Argo CD would try to deploy it.
render_info() {
  local f used=""
  for f in "${layers[@]}"; do
    case "$f" in "$work"/*) f="platform identity" ;; "$repo_dir"/*) f="${f#"$repo_dir/"}" ;; *) f="$(rel "$f")" ;; esac
    used="$used$f"$'\n'
  done
  N="$name" NS="$ns" REPO="$repository" SHA="${SOURCE_SHA:-}" PR="$provider" E="$env" R="$region" C="$cluster" PRR="$preg" T="$target" ST="$storage" \
    M="$mode" P="$placed" U="$unlock" CN="$chart_name" CV="$chart_version" CS="$chart_src" PC="$platform_commit" F="${used%$'\n'}" yq -n '
    .service = strenv(N) | .namespace = strenv(NS)
    | .source = {"repository": strenv(REPO), "commit": strenv(SHA)}
    | .cluster = {"name": strenv(C), "provider": strenv(PR), "environment": strenv(E), "region": strenv(R), "providerRegion": strenv(PRR), "target": strenv(T), "storage": strenv(ST)}
    | .placement = {"mode": strenv(M), "regions": (strenv(P) | split(",")), "regionalUnlock": strenv(U)}
    | .chart = {"name": strenv(CN), "version": strenv(CV), "source": strenv(CS)}
    | .platform = {"commit": strenv(PC)}
    | .values = (strenv(F) | split("\n")) | .values head_comment = "lowest to highest precedence"
    | del(.source.commit | select(. == "")) | del(.placement.regionalUnlock | select(. == ""))
    | (.. | select(tag == "!!str")) style = "double"' >"$out/RENDER_INFO" # quoted, or a commit like 12e4567 is read as a number
}

signed_from() { # <name> <repository>: images the platform's build made from it
  cat <<EOF
    - name: $1
      cosign:
        keyless:
          identities:
            - issuer: $BUILD_ISSUER
              subject: $BUILD_WORKFLOW
          additionalExtensions: { githubWorkflowRepository: "$2" }
EOF
}

# What the chart renders, so what a tenant's deploy may contain: <group> <kind> <plural>. "core" is Kubernetes' group without a name.
DEPLOY_KINDS='core Service services
core ServiceAccount serviceaccounts
apps Deployment deployments
autoscaling HorizontalPodAutoscaler horizontalpodautoscalers
externaldns.k8s.io DNSEndpoint dnsendpoints
gateway.networking.k8s.io HTTPRoute httproutes
policy PodDisruptionBudget poddisruptionbudgets'

allowed_kinds() { # <kinds>: for an AppProject
  awk '{ print "    - { group: " ($1 == "core" ? "\"\"" : $1) ", kind: " $2 " }" }' <<<"$1"
}

# Argo CD acts as this when it deploys for the tenant (destinationServiceAccounts in its project), so Kubernetes refuses what
# isn't here, also when a project is wrong. No such account exists, so nobody can get a token for it.
deployer() { # <kinds>
  cat <<EOF
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: { name: deployer, namespace: $ns }
rules:
$(awk '{ print "  - { apiGroups: [" ($1 == "core" ? "\"\"" : $1) "], resources: [" $3 "], verbs: [get, create, update, patch, delete] }" }' <<<"$1")
  # For the owners' page: what runs, its log and what happened to it.
  - { apiGroups: [""], resources: [pods, pods/log], verbs: [get] }
  - { apiGroups: [""], resources: [events], verbs: [list] }
  - { apiGroups: [apps], resources: [replicasets], verbs: [get] }
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: { name: deployer, namespace: $ns }
roleRef: { apiGroup: rbac.authorization.k8s.io, kind: Role, name: deployer }
subjects: [{ kind: ServiceAccount, name: $ns, namespace: tenant-deployers }]
EOF
}

cluster_tenancy() {
  # Tenancy on the workload cluster: the Namespace (restricted Pod Security) and its network rules. Its
  # AppProject lives on the hub, where Argo CD runs. Generated here because nobody else writes to the repo.
  tdir="$work/out/clusters/$provider/$env/$region/$cluster/_cluster/tenants"
  mkdir -p "$tdir/$ns"
  # Unsigned images are refused in production and on KIND clusters.
  # shortcut: only reported elsewhere, until a real cluster has run one. Then refuse everywhere, and drop the label.
  local unsigned=reported action=Audit failure=Ignore
  if [ "$provider" = kind ] || [ "$env" = production ]; then
    unsigned=refused action=Deny failure=Fail
  fi
  # Copies on different machines, in production. A KIND cluster has one machine for tenants.
  local spread=""
  [ "$provider" = kind ] || [ "$env" != production ] || spread=$'\n    stonekey.xyz/spread: required # policy spread goes by it'
  cat >"$tdir/$ns/_tenant.yaml" <<EOF   # no service name starts with _
# Generated by stonekey-render.sh. Namespace $ns on $cluster, closed except for what is listed.
apiVersion: v1
kind: Namespace
metadata:
  name: $ns
  labels:
    stonekey.xyz/tenant: "$ns"
    stonekey.xyz/gateway-access: "true"
    stonekey.xyz/unsigned-images: $unsigned # policy image-build goes by it$spread
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: tenant
  namespace: $ns
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
  ingress:
    - from:
        - podSelector: {}
        - namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: envoy-gateway-system } }
  egress:
    - to:
        - podSelector: {}
    - to:
        - namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: kube-system } }
          podSelector: { matchLabels: { k8s-app: kube-dns } }
      ports: [{ protocol: UDP, port: 53 }, { protocol: TCP, port: 53 }]
---
# All the tenant's services on this cluster together (platform/inventory/quotas.yaml).
apiVersion: v1
kind: ResourceQuota
metadata: { name: tenant, namespace: $ns }
spec: { hard: { requests.cpu: "$quota_cpu", requests.memory: $quota_memory, pods: "$quota_pods" } }
---
# With a quota, Kubernetes refuses a pod that doesn't say what it needs. The chart always says it; this is for any other.
apiVersion: v1
kind: LimitRange
metadata: { name: tenant, namespace: $ns }
spec: { limits: [{ type: Container, defaultRequest: { cpu: 50m, memory: 64Mi } }] }
$(deployer "$DEPLOY_KINDS")
---
# Every image was built by the platform's workflow, from this tenant's repository or the platform's own
# (docs/platform/kyverno.md). One per tenant, because Kyverno takes only a fixed repository name.
apiVersion: policies.kyverno.io/v1
kind: NamespacedImageValidatingPolicy
metadata:
  name: image-signature
  namespace: $ns
  annotations: { argocd.argoproj.io/sync-options: SkipDryRunOnMissingResource=true } # a new cluster may not have Kyverno yet
spec:
  validationActions: [$action]
  failurePolicy: $failure # when Kyverno doesn't answer
  webhookConfiguration: { timeoutSeconds: 20 } # the first look at an image signed on GitHub took 7
  matchConstraints:
    resourceRules:
      - { apiGroups: [""], apiVersions: [v1], operations: [CREATE, UPDATE], resources: [pods] }
  validationConfigurations: { mutateDigest: false } # policies only refuse, they never change a pod
  matchImageReferences: [{ glob: "*" }]
  attestors:
$(signed_from tenant "$source_repository")
$(signed_from platform "$PLATFORM_REPO")
  validations:
    - expression: >-
        (images.containers + images.initContainers + images.ephemeralContainers)
        .all(i, verifyImageSignatures(i, [attestors.tenant, attestors.platform]) > 0)
      message: Images must be signed by the platform's build, from this repository or the platform's own.
EOF
  [ "$provider" != kind ] || trust_local_key "$tdir/$ns/_tenant.yaml"
  echo "rendered $provider/$env/$region/$cluster/$repository/$name ($target, $mode) with chart $chart_name $chart_version, platform $platform_commit"
}

ip() { local IFS=.; set -- $1; echo $((($1 << 24) + ($2 << 16) + ($3 << 8) + $4)); } # <a.b.c.d>  -> number
overlap() { # <cidr> <cidr>
  local bits="${1#*/}"; [ "$bits" -le "${2#*/}" ] || bits="${2#*/}"
  [ $(($(ip "${1%/*}") >> (32 - bits))) -eq $(($(ip "${2%/*}") >> (32 - bits))) ]
}

# Private addresses could be the platform's own, or the cloud's metadata.
private="0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 224.0.0.0/3"

https='      toPorts: [{ ports: [{ port: "443", protocol: TCP }] }]'
# Where this cluster's buckets are, for a service that claims one: as a rule. It opens the storage
# service, not one bucket: they share addresses. What a service may do there is up to its cloud identity.
storage_rule() {
  local names="" service="" port=""
  case "$provider/$storage" in
    # Local: the forwarding Services in local/scripts/register-cluster.sh. Only the port, not all that address has.
    kind/s3)            service=aws-emulator port=4566 ;;
    kind/s3-compatible) service=s3-compatible port=3900 ;;
    */s3)               names="s3.$preg.amazonaws.com" ;;
    */gcs)              names="storage.googleapis.com" ;;
    # shortcut: add the site's storage address to the inventory before the first real self-hosted site.
    *) echo "note: $cluster: $name can't reach its bucket, the inventory has no address for $storage storage" >&2; return ;;
  esac
  if [ -n "$names" ]; then echo "    - toFQDNs: [{ matchName: $names }, { matchPattern: '*.$names' }]"$'\n'"$https"
  else
    echo "    - toServices: [{ k8sService: { serviceName: $service, namespace: $service } }]"
    echo "      toPorts: [{ ports: [{ port: \"$port\", protocol: TCP }] }]"
  fi
}

# The AWS role a service with a bucket runs as, on the hub. Each of its buckets adds its own permission to
# the role (claims/bucket/composition.yaml). Written here and not by a claim, because a service has one role for all
# its buckets. The delivery check keeps tenants out of this folder.
aws_role() {
  [ "$storage" = s3 ] && grep -q '^kind: Bucket$' /dev/null "$out"/claims/*.yaml || return 0
  local dir id="$ns-$name" hash
  dir="$work/out/clusters/_hub/$(hub_of "$cluster")/tenants/$ns/$name/$env"
  hash="$(printf '%s/%s/%s' "$cluster" "$ns" "$name" | git hash-object --stdin | cut -c1-8)"
  id="${id:0:55}"; mkdir -p "$dir"
  meta() { # <external name line>: same name and namespace for both. The kinds may not exist yet on a new hub.
    printf 'metadata:\n  name: %s\n  namespace: %s\n  annotations:\n    argocd.argoproj.io/sync-options: SkipDryRunOnMissingResource=true\n%s' "$cluster--$name" "$ns" "${1:-}"
  }
  {
    echo "# Generated by stonekey-render.sh for $repository/$name on $cluster."
    printf 'apiVersion: iam.aws.m.upbound.io/v1beta1\nkind: Role\n'
    meta "    crossplane.io/external-name: $id-$hash"$'\n'
    cat <<EOF
spec:
  forProvider:
    description: Stonekey service $repository/$name on $cluster
    assumeRolePolicy: '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"pods.eks.amazonaws.com"},"Action":["sts:AssumeRole","sts:TagSession"]}]}'
  providerConfigRef: { kind: ClusterProviderConfig, name: default }
EOF
    if [ "$provider" = eks ]; then
      printf -- '---\napiVersion: eks.aws.m.upbound.io/v1beta1\nkind: PodIdentityAssociation\n'; meta
      cat <<EOF
spec:
  forProvider:
    region: $preg
    clusterName: $cluster
    namespace: $ns
    serviceAccount: $name
    roleArnRef: { name: $cluster--$name }
  providerConfigRef: { kind: ClusterProviderConfig, name: default }
EOF
    fi
  } >"$dir/$cluster.yaml"
}

# What this service may connect to besides the default, from its own `network` values. It opens only this
# side: the other tenant has to list this one too (docs/platform/network-isolation.md).
network_rules() {
  local net from="" to="" hosts="" claimed="" h t c r port o='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
  net="$(yq ea '. as $f ireduce ({}; . * $f) | .network // {}' "${layers[@]}")"
  get() { yq "$1" <<<"$net"; }
  peer() { # <org>/<repo>
    t="$(tr '[:upper:]' '[:lower:]' <<<"$1")"
    [[ "$t" =~ ^[a-z0-9]+(-[a-z0-9]+)*/[a-z0-9]+(-[a-z0-9]+)*$ ]] || die "network: tenant '$1' must be <org>/<repo>"
    echo "        - namespaceSelector: { matchLabels: { kubernetes.io/metadata.name: ${t/\//--} } }"
  }
  while IFS= read -r t; do from+="    - from:"$'\n'"$(peer "$t")"$'\n'; done < <(get '.allowFrom[]')
  while IFS= read -r t; do to+="    - to:"$'\n'"$(peer "$t")"$'\n'; done < <(get '.allowTo.tenants[]')
  while IFS=' ' read -r port c; do
    [[ "$c" =~ ^$o\.$o\.$o\.$o/(3[0-2]|[12]?[0-9])$ ]] || die "network: '$c' must be an IPv4 range, like 203.0.113.0/24"
    for r in $private; do
      ! overlap "$c" "$r" || die "network: '$c' includes private or reserved addresses ($r)"
    done
    { [[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$port" -le 65535 ]; } || die "network: '$c' needs a port from 1 to 65535"
    to+="    - to: [{ ipBlock: { cidr: $c } }]"$'\n'"      ports: [{ protocol: TCP, port: $port }]"$'\n'
  done < <(get '.allowTo.ranges[] | (.port | tostring) + " " + .cidr')
  while IFS= read -r h; do
    h="$(tr '[:upper:]' '[:lower:]' <<<"$h")"
    { [[ "$h" =~ ^([a-z0-9]([-a-z0-9]*[a-z0-9])?\.)+[a-z]([-a-z0-9]*[a-z0-9])$ ]] && [ "${#h}" -le 253 ] \
        && [[ ! "$h" =~ \.(local|internal|localhost)$ ]]; } || die "network: '$h' must be an exact public name, like api.example.com"
    hosts+="        - matchName: $h"$'\n'
  done < <(get '.allowTo.hosts[]')
  ! grep -q '^kind: Bucket$' /dev/null "$out"/claims/*.yaml || claimed="$(storage_rule)"
  [ -n "$from$to$hosts$claimed" ] || return 0
  echo "# Generated by stonekey-render.sh from the network values and claims of $repository/$name." >"$tdir/$ns/$name.yaml"
  [ -z "$from$to" ] || {
    cat <<EOF
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: $name, namespace: $ns }
spec:
  podSelector: { matchLabels: { app.kubernetes.io/instance: $name } }
  policyTypes: [Ingress, Egress]
EOF
    [ -z "$from" ] || printf '  ingress:\n%s' "$from"
    [ -z "$to" ] || printf '  egress:\n%s' "$to"
  } >>"$tdir/$ns/$name.yaml"
  [ -n "$hosts$claimed" ] || return 0
  # Names need Cilium, which learns their addresses from the DNS answers it passes on.
  {
    cat <<EOF
---
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata: { name: $name, namespace: $ns }
spec:
  endpointSelector: { matchLabels: { app.kubernetes.io/instance: $name } }
  egress:
    - toEndpoints: [{ matchLabels: { k8s:io.kubernetes.pod.namespace: kube-system, k8s-app: kube-dns } }]
      toPorts: [{ ports: [{ port: "53", protocol: ANY }], rules: { dns: [{ matchPattern: '*' }] } }]
EOF
    [ -z "$claimed" ] || echo "$claimed"
    # Whoever runs a listed name can point it at a private address, so those stay closed on its port.
    # shortcut: IPv4 only, like the clusters. Add the private IPv6 ranges before turning IPv6 on.
    [ -z "$hosts" ] || printf '    - toFQDNs:\n%s%s\n  egressDeny:\n    - toCIDR: [%s]\n%s\n' "$hosts" "$https" "${private// /, }" "$https"
  } >>"$tdir/$ns/$name.yaml"
}

# --- Per provider, then the GitOps repo ---


# The tenant's Namespace for claims and its AppProjects, for each hub of a rendered cluster.
# <namespace>         workloads: the tenant namespace on every workload cluster of this hub that hosts
#                     it (inventory), so a later placement change needs no edit. Never the hub.
# <namespace>.claims  the tenant namespace on the hub, and only the platform's claim APIs. A namespace
#                     can't contain a dot, so this can't clash with another tenant's project.
# The finalizer keeps a project until its Applications are gone; without it they can't be deleted.
# Who owns exactly this pattern, in the file GitHub would use. The last such line wins; no other pattern counts, even
# one that covers it, so access is only ever given on purpose.
# Without a pattern: everyone who owns anything.
# Sets $people (GitHub names) and $teams (as Dex sends them, <org>:<team>), comma-separated. Email addresses don't count.
read_owners() { # [pattern]
  local f owners=""
  for f in "$repo_dir"/.github/CODEOWNERS "$repo_dir"/CODEOWNERS "$repo_dir"/docs/CODEOWNERS; do
    [ -f "$f" ] || continue
    owners="$(sed 's/#.*//' "$f" | tr -d '\r' | P="${1:-}" awk 'NF { p = $1; $1 = ""; o[p] = $0 } END { if (ENVIRON["P"] != "") print o[ENVIRON["P"]]; else for (p in o) print o[p] }' | tr -s ' \t' '\n')"; break
  done
  people="$(sed -nE 's/^@([A-Za-z0-9_-]+)$/\1/p' <<<"$owners" | sort -u | paste -sd, -)"
  teams="$(sed -nE 's/^@([A-Za-z0-9-]+)\/([A-Za-z0-9._-]+)$/\1:\2/p' <<<"$owners" | sort -u | paste -sd, -)"
}

# In OpenBao on the hub: $people and $teams set and replace the values under a path and see their names, but never
# read one. One role per kind of owner, because a role's conditions must all hold.
owner_access() { # <suffix for the objects> <role> <path>
  [ -n "$people$teams" ] || return 0
  cat <<EOF
---
apiVersion: vault.vault.m.upbound.io/v1alpha1
kind: Policy
metadata: { name: owners$1, namespace: $ns }
spec:
  forProvider:
    name: owners--$2
    policy: |
      path "secret/data/$3/*" { capabilities = ["create", "update", "patch"] }
      path "secret/metadata/$3/*" { capabilities = ["read", "list"] }
  providerConfigRef: { kind: ClusterProviderConfig, name: openbao }
EOF
  owner_role "owners$1" "$2" preferred_username "$people" "$2"
  owner_role "owner-teams$1" "$2.team" groups "$teams" "$2"
}
owner_role() { # <object> <role> <claim> <who> <policy>
  [ -n "$4" ] || return 0
  cat <<EOF
---
apiVersion: jwt.vault.m.upbound.io/v1alpha1
kind: AuthBackendRole
metadata: { name: $1, namespace: $ns }
spec:
  forProvider:
    backend: oidc
    roleName: $2
    roleType: oidc
    userClaim: preferred_username
    boundClaims: { $3: "$4" }
    oidcScopes: [profile, groups]
    # shortcut: the local page. A real hub needs its own address here, from the inventory.
    allowedRedirectUris: ["http://localhost:8200/ui/vault/auth/oidc/oidc/callback"]
    tokenPolicies: [owners--$5]
    tokenTtl: 3600
    tokenMaxTtl: 3600
  providerConfigRef: { kind: ClusterProviderConfig, name: openbao }
EOF
}

# In Argo CD: $people and $teams see this project's applications, re-sync them and restart their pods. Nothing else, so what
# runs still only changes through git. A GitHub name can't contain the ":" of a team, so the two can't be confused.
project_owners() { # <project>
  [ -n "$people$teams" ] || return 0
  cat <<EOF
  roles:
    - name: owners
      description: Owners of * in the CODEOWNERS of $repository
      groups: [$(tr , '\n' <<<"$people,$teams" | sed '/^$/d; s/.*/"&"/' | paste -sd, -)]
      policies:
        - p, proj:$1:owners, applications, get, $1/*, allow
        - p, proj:$1:owners, applications, sync, $1/*, allow
        - p, proj:$1:owners, applications, action/apps/Deployment/restart, $1/*, allow
        - p, proj:$1:owners, logs, get, $1/*, allow
EOF
}

hub_tenancy() {
  local h git
  for h in $(awk 'NR == FNR { hub[$1] = $2; next } { print hub[$4] }' "$work/hubs" "$work/plan" | sort -u); do
    hdir="$work/out/clusters/_hub/$h/tenants/$ns"; mkdir -p "$hdir"
    git="${GITOPS_URL:-$(H="$h" yq '.clusters[] | select(.cluster == strenv(H)) | .git' "$INVENTORY")}"
    read_owners; viewers="$(printf '%s,%s' "$people" "$teams" | sed 's/^,//; s/,$//')"
    read_owners '*'
    {
      cat <<EOF
# Generated by stonekey-render.sh. Tenancy for namespace $ns on hub $h.
apiVersion: v1
kind: Namespace
metadata:
  name: $ns
  labels:
    stonekey.xyz/tenant: "$ns"
    stonekey.xyz/repository-id: "$id"
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/warn: restricted
  annotations:
    stonekey.xyz/viewers: "$viewers" # who may see its logs, metrics and traces in Grafana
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
  sourceRepos: [$git]
  destinations:
EOF
      awk -v h="$h" 'NR == FNR { hub[$1] = $2; next } hub[$4] == h { print $4 }' "$work/hubs" "$work/inventory" | sort -u |
        while read -r c; do echo "    - { name: $c, namespace: $ns }"; done
      cat <<EOF
  clusterResourceWhitelist: []
  # Only what the chart renders. Everything else is the platform's, even inside the tenant namespace,
  # and add-ons bring new kinds that could open something, like a Kyverno exception.
  namespaceResourceWhitelist:
$(allowed_kinds "$DEPLOY_KINDS")
  destinationServiceAccounts: [{ server: "*", namespace: $ns, defaultServiceAccount: "tenant-deployers:$ns" }]
$(project_owners "$ns")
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
  sourceRepos: [$git]
  destinations:
    - { server: https://kubernetes.default.svc, namespace: $ns }
  clusterResourceWhitelist: []
  namespaceResourceWhitelist:
$(allowed_kinds "$claim_kinds")
  destinationServiceAccounts: [{ server: https://kubernetes.default.svc, namespace: $ns, defaultServiceAccount: "tenant-deployers:$ns" }]
$(project_owners "$ns.claims")
$(deployer "$claim_kinds")
EOF
      owner_access "" "$ns" "$ns"
    } >"$hdir/_tenant.yaml"
    # The owners of this service's folder: the same, for its own secrets only.
    [ "$svc" != "$repo_dir" ] || continue
    read_owners "${svc#"$repo_dir"}/"; [ -n "$people$teams" ] || continue
    mkdir -p "$hdir/$name"
    { echo "# Generated by stonekey-render.sh from CODEOWNERS. Who may enter the secrets of $repository/$name."
      owner_access "--$name" "$ns--$name" "$ns/$name"; } >"$hdir/$name/_owners.yaml"
  done
}

# Replace this service's output (rendered providers only), and drop tenancy nobody uses any more.
# Leave out what a LOCK covers (docs/platform/locks.md). One locked change holds its whole environment, everywhere, so
# its regions stay on one version. Sets $held, one line per lock.
hold_locked() { # <the new state>
  local path lock env line envs_held="" e
  held=""
  [ -n "$(find "$GITOPS_DIR" -name LOCK -not -path '*/.git/*' | head -1)" ] || return 0
  while read -r path; do
    lock="$(lock_over "$GITOPS_DIR" "$path")"; [ -n "$lock" ] || continue
    case "$path" in
      clusters/_hub/*/tenants/*/*/*/*) env="$(cut -d/ -f7 <<<"$path")" ;;
      clusters/_hub/*) env="everything" ;;   # shared by all environments
      *) env="$(cut -d/ -f3 <<<"$path")" ;;
    esac
    line="$env held: locked at $lock ($(tr '\n' ' ' <"$GITOPS_DIR/$lock" | sed 's/ *$//'))"
    grep -qxF "$line" <<<"$held" || held="$held$line"$'\n'
    envs_held="$envs_held $env"
  done < <(cd "$work" && mkdir -p old && cp -R "$GITOPS_DIR/clusters" old/ && { diff -rqN old new || true; } | sed -nE 's/^Files old\/(.*) and new\/.* differ$/\1/p')
  case "$envs_held " in *" everything "*) rm -rf "$1/clusters"; cp -R "$GITOPS_DIR/clusters" "$1/"; return ;; esac
  for e in $(tr ' ' '\n' <<<"$envs_held" | sort -u); do
    for path in "$1"/clusters/*/"$e" "$1"/clusters/_hub/*/tenants/"$ns/$name/$e"; do rm -rf "$path"; done
    for path in "$GITOPS_DIR"/clusters/*/"$e" "$GITOPS_DIR"/clusters/_hub/*/tenants/"$ns/$name/$e"; do
      line="$1/${path#"$GITOPS_DIR/"}"; mkdir -p "$(dirname "$line")"; cp -R "$path" "$line"
    done
  done
}

write_output() {
  if [ "${GITOPS_MODE:-repo}" = monorepo ]; then mkdir -p "$GITOPS_DIR"
  else [ -d "$GITOPS_DIR/.git" ] || GITOPS_DIR="$GITOPS_DIR" init >/dev/null; fi
  # The new state is made next to the old one, so locked changes can be left out before anything is written.
  local new="$work/new"; mkdir -p "$new" "$GITOPS_DIR/clusters"; cp -R "$GITOPS_DIR/clusters" "$new/"
  # Only where the service asks to run. Anywhere else it keeps running as it is (docs/platform/where-a-service-runs.md).
  local e
  for p in $providers; do for e in $may_envs; do
    for old in "$new/clusters/$p/$e"/*/*/{"$repository/$name","_cluster/tenants/$ns/$name.yaml"}; do
      [ ! -e "$old" ] || find "$old" -type f ! -name LOCK -delete
    done
    { grep -lE "^# Bucket [^ ]+ of $ns/$name\$" /dev/null "$new/clusters/$p/$e"/*/_buckets/*.yaml || true; } | tr '\n' '\0' | xargs -0 rm -f
  done; done
  for old in "$new"/clusters/*/*/*/*/"$repository/$name"/workload.yaml; do
    IFS=/ read -r p e _ <<<"${old#"$new/clusters/"}"
    { grep -qxF -- "$p" <<<"$may_providers" && grep -qxF -- "$e" <<<"$may_envs"; } || echo "still running, but not asked for any more: $name, $e on $p. Ask the platform to remove it"
  done | sort -u >&2
  # On the hubs too, but not what belongs to a cluster this render leaves alone (PROVIDERS).
  local other="" p c who
  while read -r p c; do case " $providers " in *" $p "*) ;; *) other="$other $c $(hub_of "$c")" ;; esac
  done < <(yq '.clusters[] | select((.role // "workload") == "workload") | .provider + " " + .cluster' "$INVENTORY")
  for old in "$new"/clusters/_hub/*/tenants/"$ns/$name"/{_owners,*/*}.yaml; do
    e="$(basename "$(dirname "$old")")"; [ "$(basename "$old")" = _owners.yaml ] || grep -qxF -- "$e" <<<"$may_envs" || continue
    who="$(basename "$old" .yaml)"; [ "$who" != _owners ] || who="$(cut -d/ -f1 <<<"${old#"$new/clusters/_hub/"}")"
    case "$other " in *" $who "*) ;; *) rm -f "$old" ;; esac
  done
  cp -R "$work/out/clusters" "$new/"
  # Drop tenancy for namespaces that no longer have any service on a cluster.
  for t in "$new"/clusters/*/*/*/*/_cluster/tenants/*; do
    cdir="$(dirname "$(dirname "$(dirname "$t")")")"; tns="$(basename "$t")"
    [ -n "$(find "$cdir/${tns/--//}" -type f ! -name LOCK 2>/dev/null)" ] || rm -rf "$t"
  done
  hold_locked "$new"
  # Drop hub tenancy for namespaces with no service left on any cluster of that hub. One with a
  # repository ID stays, so nobody else can take the name and whatever data is left under it.
  local h left
  for t in "$new"/clusters/_hub/*/tenants/*/_tenant.yaml; do
    tns="$(basename "$(dirname "$t")")"; h="$(cut -d/ -f1 <<<"${t#"$new/clusters/_hub/"}")"; left=""
    for old in "$new"/clusters/*/*/*/*/"${tns/--//}"/*; do
      c="$(cut -d/ -f4 <<<"${old#"$new/clusters/"}")"; c="$(hub_of "$c")"
      if [ -z "$c" ] || [ "$c" = "$h" ]; then left=yes; break; fi # a cluster no longer in the inventory counts for every hub
    done
    [ -n "$left" ] || grep -q '^    stonekey.xyz/repository-id: "[0-9]' "$t" || rm -f "$t"
  done
  find "$new/clusters" -type d -empty -delete 2>/dev/null || true
  rm -rf "$GITOPS_DIR/clusters"
  [ ! -d "$new/clusters" ] || cp -R "$new/clusters" "$GITOPS_DIR/"

  if [ -z "${NO_COMMIT:-}" ] && [ "${GITOPS_MODE:-repo}" != monorepo ]; then
    commit_as_bot "$GITOPS_DIR" "render $repository/$name (platform $platform_commit)"
  fi
}

read_service
platform_commit="$(git -C "$infra" rev-parse --short HEAD 2>/dev/null || echo unknown)"
[ -z "$(git -C "$infra" status --porcelain -- charts platform 2>/dev/null)" ] || platform_commit="$platform_commit+dirty"
load_platform
make_plan
while read -r provider env region cluster target storage mode placed unlock_b64; do
  unlock="$(printf %s "$unlock_b64" | base64 -d 2>/dev/null || true)"
  tf="$TARGETS_DIR/$target.yaml"   # platform-owned, not part of the chart
  [ -f "$tf" ] || die "target '$target' (cluster $cluster): $tf not found"
  out="$work/out/clusters/$provider/$env/$region/$cluster/$repository/$name"; mkdir -p "$out"
  pick_chart
  add_claims
  platform_identity
  stored_buckets
  render_workload
  check_quota
  render_info
  cluster_tenancy
  network_rules
  aws_role
done <"$work/plan"
hub_tenancy
write_output
# 3: the rest is written, so the caller can still deploy it.
[ -z "$held" ] || { printf '%s' "$held" >&2; exit 3; }
