#!/usr/bin/env bash
# Deliver a service to the repository that says what runs on the clusters (docs/platform/github-delivery.md).
# Separate steps, so the one that reads tenant input has no write credential (.github/workflows/tenants.yml):
#
#   deliver.sh render <service-dir> <patch>   check it, render it, and save the changes as patches:
#                                             <patch> for everything but production, <patch>.<region> for each production region
#   deliver.sh copy <patch>                   refuse anything but the tenant's own files outside production, then push
#   deliver.sh rollout <patch>                production: once acceptance is healthy, one region after another
#
# <patch> is an absolute path. Next to it, <patch>.held says what a LOCK held back.
# Env: REPOSITORY (<org>/<repo>) and REPOSITORY_ID of the tenant; copy and rollout also need SOURCE_SHA, render records it.
# PROVIDERS: which providers to render for (default: every real one). DEPLOY_DIR: a checkout of that repository
# (default: build/deploy; without one, it is cloned with no key, to read).
# rollout asks Argo CD through kubectl: HUB_CONTEXT (default: the current one), HEALTHY_TIMEOUT in seconds (default 900).
set -euo pipefail

infra="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=shared.sh
. "$infra/platform/render/shared.sh"
die() { echo "error: $*" >&2; exit 1; }
repo="${DEPLOY_DIR:-$infra/build/deploy}"
export GITOPS_URL="https://github.com/$DEPLOY_REPO" # where a hub reads what we write
newest() { git -C "$repo" fetch -q origin main; git -C "$repo" checkout -q --detach FETCH_HEAD; }

# "<provider> <env> <region> <cluster> <hub>" for each real cluster, in the order of the inventory.
clusters() { yq '.clusters[] | select(.provider != "kind" and .role != "mgmt") | [.provider, .env, .region, .cluster, .hub] | join(" ")' "$infra/platform/inventory/clusters.yaml"; }
production_regions() { clusters | awk '$2 == "production" && !seen[$3]++ { print $3 }'; }
# The files of production, or of one region of it, as git patterns. A hub with only production clusters is production
# too: a tenant's setup there goes with the first region that needs it.
production() { # [region]
  if [ -z "${1:-}" ]; then
    echo 'clusters/*/production/**'; echo 'clusters/_hub/*/tenants/*/*/production/**'
  fi
  clusters | R="${1:-}" awk '
    { p[NR] = $1; e[NR] = $2; r[NR] = $3; c[NR] = $4; h[NR] = $5; if ($2 != "production") shared[$5] = 1 }
    END { for (i = 1; i <= NR; i++) if (e[i] == "production") {
      here = (ENVIRON["R"] == "" || ENVIRON["R"] == r[i])
      if (here && ENVIRON["R"] != "") {
        print "clusters/" p[i] "/production/" r[i] "/" c[i] "/**"
        print "clusters/" p[i] "/production/" r[i] "/_buckets/**"
        print "clusters/_hub/" h[i] "/tenants/*/*/production/" c[i] ".yaml" }
      if (!shared[h[i]] && !hub[h[i]]++ && here) {
        print "clusters/_hub/" h[i] "/tenants/*/_tenant.yaml"
        print "clusters/_hub/" h[i] "/tenants/*/*/_owners.yaml" } } }'
}
# git diff --cached <args>, for the files in or outside production, or in or outside one region of it.
staged() { # <in|out> <region, or nothing> <args...>
  local magic=glob path paths=(); [ "$1" = in ] || { magic=exclude,glob; paths=(clusters); }
  while read -r path; do paths+=(":($magic)$path"); done < <(production "$2")
  git -C "$repo" diff --cached --no-renames "${@:3}" -- "${paths[@]}"
}

# Built from this tenant's repository or the platform's own (platform/images), by our build workflow on main, on GitHub's own machines. Says why not.
# One signature has to prove all of it, so each is checked by itself and its machine read from its own certificate:
# a tenant can run our workflow on a machine it controls, and Cosign has no option for that.
signed() { # <image>
  local tmp bundle repo by
  [[ "$1" =~ ^[^@]+@sha256:[a-f0-9]{64}$ ]] || { echo "has no digest"; return 1; }
  tmp="$(mktemp -d)"
  cosign download signature "$1" >"$tmp/all" 2>"$tmp/err" || { echo "has no signature we can read ($(tail -1 "$tmp/err"))"; rm -r "$tmp"; return 1; }
  while IFS= read -r bundle; do
    printf '%s\n' "$bundle" >"$tmp/one"
    by=""
    for repo in "$REPOSITORY" "$PLATFORM_REPO"; do
      cosign verify-blob-attestation --bundle "$tmp/one" --type https://sigstore.dev/cosign/sign/v1 \
        --digest "${1##*:}" --digestAlg sha256 --certificate-oidc-issuer "$BUILD_ISSUER" \
        --certificate-identity "$BUILD_WORKFLOW" \
        --certificate-github-workflow-repository "$repo" >/dev/null 2>&1 && { by="$repo"; break; }
    done
    [ -n "$by" ] || continue
    yq -p json -oy '.verificationMaterial.certificate.rawBytes' "$tmp/one" | base64 -d | openssl x509 -inform DER -noout -text |
      grep -A1 -F '1.3.6.1.4.1.57264.1.11:' | grep -c '[^-a-z]github-hosted$' >/dev/null || continue
    rm -r "$tmp"; return 0
  done <"$tmp/all"
  rm -r "$tmp"; echo "is not signed by the platform's build of $REPOSITORY"; return 1
}

render() { # <service-dir> <patch>
  "$infra/platform/render/validate.sh" "$1"
  PROVIDERS="${PROVIDERS:-$(clusters | cut -d' ' -f1 | sort -u | tr '\n' ' ')}"
  [ -n "$PROVIDERS" ] || die "the inventory has no real cluster"
  local r=0 region image why; rm -f "$2" "$2".*
  PROVIDERS="$PROVIDERS" GITOPS_MODE=monorepo GITOPS_DIR="$repo" REPO_DIR="${REPO_DIR:-$infra}" "$infra/platform/render/stonekey-render.sh" "$1" 2>"$2.log" || r=$?
  cat "$2.log" >&2
  # What a LOCK held is reported at the end, after the rest is deployed.
  case $r in 0) ;; 3)
    grep " held: locked at " "$2.log" | grep -v '^production ' >"$2.held" || rm "$2.held"
    grep '^production held: ' "$2.log" >"$2.refused" || rm "$2.refused" ;;
  *) exit "$r" ;; esac
  yq 'select(.kind == "Component") | .metadata.name' "$1/catalog-info.yaml" >"$2.service"
  git -C "$repo" add -A -- clusters
  staged out "" --binary >"$2"
  for image in $(images out); do why="$(signed "$image")" || echo "warning: $image $why" >&2; done
  for image in $(images in); do why="$(signed "$image")" || echo "production refused: $image $why" | tee -a "$2.refused" >&2; done
  [ ! -s "$2.refused" ] || return 0
  for region in $(production_regions); do staged in "$region" --binary >"$2.$region"; done
}
images() { # <in|out>: the images in changed workloads, in or outside production. Not on kind: its registry is on somebody's laptop
  local f
  for f in $(staged "$1" "" --name-only --diff-filter=d | grep '/workload\.yaml$' | grep -v '^clusters/kind/'); do
    yq -N '.. | select(tag == "!!map" and has("image")) | .image | select(tag == "!!str")' "$repo/$f"
  done | sort -u
}

# Whose bucket a file on stdin is, or nothing if it is anything but one bucket.
bucket_owner() { yq -N ea '[.] | select(length == 1) | .[0] | select(.kind == "StoredBucket" and .metadata.namespace == "stonekey-buckets") | .metadata.labels."stonekey.xyz/tenant"'; }

# Every staged change must be a regular file the renderer writes for this tenant, outside production or in this region.
check_paths() { # [region]
  local ns="${repository/\//--}" n='[a-z0-9-]+' tab=$'\t' own changes bad
  own="clusters/(_hub/$n/tenants/$ns/(_tenant|$n/_owners|$n/$n/$n)\.yaml|$n/$n/$n/$n/(_cluster/tenants/$ns/(_tenant|$n)\.yaml|$repository/$n/(workload\.yaml|RENDER_INFO|claims/[^/]+\.yaml))|$n/$n/$n/_buckets/$n\.yaml)"
  changes="$(git diff --cached --raw --no-renames)"
  bad="$(grep -Ev "^:[0-7]+ (100644|000000) [^$tab]+$tab$own\$" <<<"$changes" || true
    if [ -n "${1:-}" ]; then staged out "$1" --name-only; else staged in "" --name-only; fi)"
  [ -z "$bad" ] || die "not allowed for $repository: $bad"
  # A bucket's file isn't in the tenant's own folder, and gives its owner access. So it must have been this tenant's already,
  # or have the name that only this tenant's claim can get.
  local path file provider env region
  while read -r path; do
    IFS=/ read -r _ provider env region _ file <<<"$path"
    if git cat-file -e "HEAD:$path" 2>/dev/null; then [ "$(git show "HEAD:$path" | bucket_owner)" = "$ns" ] || die "not allowed for $repository: $path is another tenant's"; fi
    git cat-file -e ":$path" 2>/dev/null || continue
    [ "$(git show ":$path" | bucket_owner)" = "$ns" ] && { git cat-file -e "HEAD:$path" 2>/dev/null ||
      [ "$file" = "$(bucket_id "$provider" "$env" "$region" "$ns" "$(git show ":$path" | yq '.metadata.labels."stonekey.xyz/logical-name"')").yaml" ]; } ||
      die "not allowed for $repository: $path is not its bucket"
  done < <(git diff --cached --name-only --no-renames | grep '/_buckets/' || true)
  # The renderer leaves out what is locked. This catches a lock added since then.
  local lock
  while read -r path; do
    lock="$(lock_over "$repo" "$path")"
    [ -z "$lock" ] || die "locked since the render, at $lock ($(cat "$lock")); run the delivery again"
  done < <(git diff --cached --name-only --no-renames)
  check_setup
}

# Argo CD applies a tenant's setup with its own full rights (platform/bootstrap/root-apps.yaml), so its content is never taken on trust.
# It is made here again from the little a tenant decides in it, read back from the files: who the owners are, and where
# each service may connect. Anything that doesn't come out exactly the same is refused.
# shortcut: assumes every cluster takes this tenant. Give it the real placement when the inventory has a tenants list.
check_setup() ( # a shell of its own, for the trap
  ns="${repository/\//--}" inventory="$infra/platform/inventory/clusters.yaml"
  files="$(git diff --cached --name-only --no-renames --diff-filter=d | grep -E "^clusters/(_hub/|([^/]+/){4}_cluster/)" || true)"
  [ -n "$files" ] || exit 0
  tmp="$(mktemp -d "$(dirname "$repo")/setup.XXXXXX")"; trap 'rm -rf "$tmp"' EXIT   # there, because the renderer looks next to it for this machine's signing key
  mini="$tmp/mini"
  # Only what these files need: their own providers, and one for each hub.
  providers="$({ grep -v '^clusters/_hub/' <<<"$files" | cut -d/ -f2
    for hub in $(sed -n 's#^clusters/_hub/\([^/]*\)/.*#\1#p' <<<"$files" | sort -u); do H="$hub" yq '[.clusters[] | select(.hub == strenv(H)) | .provider][0] // ""' "$inventory"; done
    for cluster in $(sed -nE 's#^clusters/_hub/([^/]+/){5}([^/]+)\.yaml$#\2#p' <<<"$files" | sort -u); do C="$cluster" yq '.clusters[] | select(.cluster == strenv(C)) | .provider' "$inventory"; done
    } | sort -u | xargs)"
  # Our own empty chart: the workload isn't compared, and any Helm can render it.
  mkdir -p "$tmp/chart"; echo '{}' >"$tmp/chart/values.yaml"; printf 'apiVersion: v2\nname: none\nversion: 0.0.0\n' >"$tmp/chart/Chart.yaml"
  names() { tr -d '" ' | tr , '\n' | sed -nE 's/:/\//; s/^./@&/p' | paste -sd' ' -; }   # as in CODEOWNERS
  staged_file() { git show ":$1"; }
  for svc in $(sed -nE "s#^clusters/_hub/[^/]+/tenants/$ns/([^/]+)/.*#\1#p; s#.*/_cluster/tenants/$ns/([^_][^/]*)\.yaml\$#\1#p" <<<"$files" | sort -u) _; do
    rm -rf "$mini" "$tmp/made"; mkdir -p "$mini/service/deploy"
    printf 'kind: Component\nmetadata: { name: %s }\n' "${svc/#_/setup}" >"$mini/service/catalog-info.yaml"
    while read -r f; do
      case "$f" in
        clusters/_hub/*/_tenant.yaml)
          { echo "/viewers $(staged_file "$f" | sed -nE 's/^    stonekey\.xyz\/viewers: ("[^"]*").*/\1/p' | names)"
            echo "* $(staged_file "$f" | sed -nE 's/^      groups: \[(.*)\]$/\1/p' | head -1 | names)"; } >>"$mini/CODEOWNERS" ;;
        */"$svc/_owners.yaml") echo "/service/ $(staged_file "$f" | sed -nE 's/^    boundClaims: \{ [a-z_]+: ("[^"]*") \}$/\1/p' | paste -sd, - | names)" >>"$mini/CODEOWNERS" ;;
        clusters/_hub/*/"$svc"/*)   # the cloud role of a service with a bucket
          env="$(cut -d/ -f7 <<<"$f")"; cluster="$(basename "$f" .yaml)"
          region="$(C="$cluster" yq '.clusters[] | select(.cluster == strenv(C)) | .region' "$inventory")"
          with_bucket "$mini/service/deploy/env/$env/$region" ;;
        */_cluster/tenants/"$ns/$svc.yaml")
          IFS=/ read -r _ _ env region _ <<<"$f"; mkdir -p "$mini/service/deploy/env/$env/$region"
          ! grep -qE 'toServices:|matchPattern: .\*\.' <<<"$(staged_file "$f")" || with_bucket "$mini/service/deploy/env/$env/$region"
          staged_file "$f" | yq ea '[.] | (.. | select(tag == "!!map" and has("kubernetes.io/metadata.name")) | ."kubernetes.io/metadata.name") |= sub("--", "/")
            | {"network": {
                "allowFrom": [.[].spec.ingress[].from[].namespaceSelector.matchLabels."kubernetes.io/metadata.name"],
                "allowTo": {
                  "tenants": [.[].spec.egress[].to[].namespaceSelector.matchLabels."kubernetes.io/metadata.name" | select(. != null)],
                  "ranges": [.[].spec.egress[] | select(.to[0].ipBlock) | {"cidr": .to[0].ipBlock.cidr, "port": .ports[0].port}],
                  "hosts": [.[].spec.egress[] | select(.toFQDNs and ([.toFQDNs[] | has("matchPattern")] | any | not)) | .toFQDNs[].matchName]}}}' \
            >"$mini/service/deploy/env/$env/$region/values.yaml" || die "not allowed for $repository: can't read $f" ;;
      esac
    done <<<"$files"
    REPO_DIR="$mini" GITOPS_MODE=monorepo GITOPS_DIR="$tmp/made" CHART_DIR="$tmp/chart" PROVIDERS="$providers" \
      "$infra/platform/render/stonekey-render.sh" "$mini/service" >"$tmp/log" 2>&1 || { cat "$tmp/log" >&2; die "not allowed for $repository: its setup can't be made again from what it says"; }
    while read -r f; do
      case "$f" in */_tenant.yaml) [ "$svc" = _ ] || continue ;; */"$svc.yaml" | */"$svc"/*) ;; *) continue ;; esac
      staged_file "$f" | diff "$tmp/made/$f" - >&2 || die "not allowed for $repository: $f is not what the platform makes"
    done <<<"$files"
  done
)
with_bucket() { # <folder of an environment's region>
  mkdir -p "$1/claims"; printf 'apiVersion: platform.stonekey.xyz/v1alpha1\nkind: Bucket\nmetadata: { name: any }\n' >"$1/claims/any.yaml"
}

# A deploy that a LOCK held back in part is a failed run, once the rest is deployed.
finish() { # <patch> <message>
  echo "$2"; [ ! -s "$1.held" ] || { cat "$1.held" >&2; exit 1; }; exit 0
}

copy() { # <patch> [region]
  [ -s "$1" ] || finish "$1" "nothing changed"
  # It can move before the push: start again from its newest commit, never force.
  for _ in 1 2 3 4 5; do
    newest
    git apply --index --whitespace=nowarn "$1" || die "it changed since the render; run the delivery again"
    check_paths "${2:-}"
    git -c user.name="$BOT_NAME" -c user.email="$BOT_EMAIL" commit -q -m "chore: deploy $repository${2:+ to production in $2}" \
      -m "Source: $repository@$SOURCE_SHA
Checks: passed${RUN_URL:+ ($RUN_URL)}"
    if git push -q origin HEAD:refs/heads/main; then finish "$1" "deployed $repository@$SOURCE_SHA${2:+ to production in $2}"; fi
  done
  die "could not push to $DEPLOY_REPO"
}

# Argo CD has this commit, or a newer one, and is happy with the service's setup, workload and claims on each cluster.
# Says what it waits for.
happy() { # <service> <env> [region]
  local ns="${repository/\//--}" dir cluster apps found=""
  git fetch -q origin main 2>/dev/null || true   # Argo CD can be ahead of us
  # shellcheck disable=SC2086
  apps="$(kubectl ${HUB_CONTEXT:+--context "$HUB_CONTEXT"} --request-timeout=20s -n argocd get applications.argoproj.io -l "stonekey.xyz/namespace=$ns" -o json |
    yq -p json -oy '.items[] | [.metadata.labels."stonekey.xyz/component", .metadata.labels."stonekey.xyz/cluster", .metadata.labels."stonekey.xyz/service" // "-",
      .status.sync.status // "Unknown", .status.health.status // "Unknown", .status.sync.revision // "-"] | join(" ")')" || { echo "no answer from Argo CD"; return 1; }
  for dir in "$tree"/clusters/*/"$2"/${3:-*}/*/"$repository/$1"/; do
    [ -d "$dir" ] || continue
    found=1; cluster="$(basename "${dir%"/$repository/$1/"}")"
    app_ok "hub-tenant [^ ]+ -" "its setup on the hub" || return 1
    app_ok "tenant $cluster -" "its setup on $cluster" || return 1
    app_ok "service $cluster $1" "$1 on $cluster" || return 1
    [ ! -d "$dir/claims" ] || app_ok "claims $cluster $1" "the claims of $1 on $cluster" || return 1
  done
  [ -n "$found" ] || { echo "$1 doesn't run in $2${3:+/$3}"; return 1; }
}
app_ok() { # <which application> <its name, for people>
  local sync health revision
  read -r sync health revision < <(sed -nE "s/^$1 //p" <<<"$apps") || { echo "$2: not in Argo CD"; return 1; }
  [ "$sync $health" = "Synced Healthy" ] || { echo "$2: $sync, $health"; return 1; }
  git merge-base --is-ancestor "$commit" "$revision" 2>/dev/null || { echo "$2: still on an older commit"; return 1; }
}
wait_happy() { # <service> <env> [region]
  local why deadline=$(($(date +%s) + ${HEALTHY_TIMEOUT:-900})) commit; commit="$(git rev-parse HEAD)"
  until why="$(happy "$@")"; do
    [ "$(date +%s)" -lt "$deadline" ] || die "stopped: $2${3:+/$3} is not healthy ($why)"
    sleep "${HEALTHY_EVERY:-10}"
  done
  echo "healthy: $2${3:+/$3}"
}

# Production, one region after another. It stops at the first that isn't healthy, and rolls nothing back.
rollout() { # <patch>
  local region service changed=""
  [ ! -s "$1.refused" ] || { cat "$1.refused" >&2; exit 1; }
  service="$(cat "$1.service")"; [[ "$service" =~ ^[a-z0-9-]+$ ]] || die "not a service: '$service'"
  for region in $(production_regions); do
    [ -f "$1.$region" ] || die "no patch for $region; run the delivery again"
    [ ! -s "$1.$region" ] || changed="$changed $region"
  done
  [ -n "$changed" ] || { echo "nothing changed in production"; exit 0; }
  newest
  wait_happy "$service" acceptance
  for region in $changed; do
    (copy "$1.$region" "$region")
    wait_happy "$service" production "$region"
  done
}

tree="$repo"
# shortcut: without a key, so only if it is public. A private one needs the App installed on it, and its token here.
[ -e "$repo/.git" ] || git clone -q "$GITOPS_URL" "$repo"
# shortcut: a renamed repository is refused by copy, look the first name up by ID when tenants are other repositories.
repository="$(tr '[:upper:]' '[:lower:]' <<<"${REPOSITORY:?}")"
case "${1:-}" in
  render) render "${2:?service folder}" "${3:?patch file}" ;;
  copy) cd "$repo"; copy "${2:?patch file}" ;;
  rollout) cd "$repo"; rollout "${2:?patch file}" ;;
  *) die "usage: $0 render <service-dir> <patch> | copy <patch> | rollout <patch>" ;;
esac
