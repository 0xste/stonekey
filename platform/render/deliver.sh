#!/usr/bin/env bash
# Deliver a service to deploy/ on this repo's branch `deploy`, which has nothing else (docs/platform/github-delivery.md).
# Separate steps, so the one that reads tenant input has no write credential (.github/workflows/tenants.yml):
#
#   deliver.sh render <service-dir> <patch>   check it, render it, and save the changes to deploy/ as patches:
#                                             <patch> for everything but production, <patch>.<region> for each production region
#   deliver.sh copy <patch>                   refuse anything but the tenant's own files outside production, then push
#   deliver.sh rollout <patch>                production: once acceptance is healthy, one region after another
#
# <patch> is an absolute path. Next to it, <patch>.held says what a LOCK held back.
# Env: REPOSITORY (<org>/<repo>) and REPOSITORY_ID of the tenant; copy and rollout also need SOURCE_SHA, render records it.
# PROVIDERS: which providers to render for (default: every real one). DEPLOY_DIR: a checkout of the branch (default: build/deploy, made here).
# rollout asks Argo CD through kubectl: HUB_CONTEXT (default: the current one), HEALTHY_TIMEOUT in seconds (default 900).
set -euo pipefail

infra="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=shared.sh
. "$infra/platform/render/shared.sh"
die() { echo "error: $*" >&2; exit 1; }
BRANCH=deploy
repo="${DEPLOY_DIR:-$infra/build/deploy}"
export GITOPS_URL="https://github.com/$PLATFORM_REPO" # where a hub reads what we write

# The newest state of the branch. The first delivery ever starts it, with nothing in it.
newest() {
  local start found=0
  git -C "$infra" ls-remote --exit-code origin "refs/heads/$BRANCH" >/dev/null || found=$?
  case $found in
    0) git -C "$infra" fetch -q origin "$BRANCH"; start="$(git -C "$infra" rev-parse FETCH_HEAD)" ;;
    2) start="$(git -C "$infra" -c user.name="$BOT_NAME" -c user.email="$BOT_EMAIL" commit-tree -m "chore: start the branch $BRANCH" "$(git -C "$infra" mktree </dev/null)")" ;;
    *) die "can't read the branch $BRANCH" ;;
  esac
  if [ -e "$repo/.git" ]; then git -C "$repo" checkout -q --detach "$start"; else git -C "$infra" worktree add -q --detach "$repo" "$start"; fi
}

# "<provider> <env> <region> <cluster> <hub>" for each real cluster, in the order of the inventory.
clusters() { yq '.clusters[] | select(.provider != "kind" and .role != "mgmt") | [.provider, .env, .region, .cluster, .hub] | join(" ")' "$infra/platform/inventory/clusters.yaml"; }
production_regions() { clusters | awk '$2 == "production" && !seen[$3]++ { print $3 }'; }
# The files of production, or of one region of it, as git patterns. A hub with only production clusters is production
# too: a tenant's setup there goes with the first region that needs it.
production() { # [region]
  if [ -z "${1:-}" ]; then
    echo 'deploy/clusters/*/production/**'; echo 'deploy/clusters/_hub/*/tenants/*/*/production/**'
  fi
  clusters | R="${1:-}" awk '
    { p[NR] = $1; e[NR] = $2; r[NR] = $3; c[NR] = $4; h[NR] = $5; if ($2 != "production") shared[$5] = 1 }
    END { for (i = 1; i <= NR; i++) if (e[i] == "production") {
      here = (ENVIRON["R"] == "" || ENVIRON["R"] == r[i])
      if (here && ENVIRON["R"] != "") {
        print "deploy/clusters/" p[i] "/production/" r[i] "/" c[i] "/**"
        print "deploy/clusters/" p[i] "/production/" r[i] "/_buckets/**"
        print "deploy/clusters/_hub/" h[i] "/tenants/*/*/production/" c[i] ".yaml" }
      if (!shared[h[i]] && !hub[h[i]]++ && here) {
        print "deploy/clusters/_hub/" h[i] "/tenants/*/_tenant.yaml"
        print "deploy/clusters/_hub/" h[i] "/tenants/*/*/_owners.yaml" } } }'
}
# git diff --cached <args>, for the files in or outside production, or in or outside one region of it.
staged() { # <in|out> <region, or nothing> <args...>
  local magic=glob path paths=(); [ "$1" = in ] || { magic=exclude,glob; paths=(deploy); }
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
  PROVIDERS="$PROVIDERS" GITOPS_MODE=monorepo GITOPS_DIR="$repo/deploy" REPO_DIR="${REPO_DIR:-$infra}" "$infra/platform/render/stonekey-render.sh" "$1" 2>"$2.log" || r=$?
  cat "$2.log" >&2
  # What a LOCK held is reported at the end, after the rest is deployed.
  case $r in 0) ;; 3)
    grep " held: locked at " "$2.log" | grep -v '^production ' >"$2.held" || rm "$2.held"
    grep '^production held: ' "$2.log" >"$2.refused" || rm "$2.refused" ;;
  *) exit "$r" ;; esac
  yq 'select(.kind == "Component") | .metadata.name' "$1/catalog-info.yaml" >"$2.service"
  git -C "$repo" add -A -- deploy
  staged out "" --binary >"$2"
  for image in $(images out); do why="$(signed "$image")" || echo "warning: $image $why" >&2; done
  for image in $(images in); do why="$(signed "$image")" || echo "production refused: $image $why" | tee -a "$2.refused" >&2; done
  [ ! -s "$2.refused" ] || return 0
  for region in $(production_regions); do staged in "$region" --binary >"$2.$region"; done
}
images() { # <in|out>: the images in changed workloads, in or outside production. Not on kind: its registry is on somebody's laptop
  local f
  for f in $(staged "$1" "" --name-only --diff-filter=d | grep '/workload\.yaml$' | grep -v '^deploy/clusters/kind/'); do
    yq -N '.. | select(tag == "!!map" and has("image")) | .image | select(tag == "!!str")' "$repo/$f"
  done | sort -u
}

# Whose bucket a file on stdin is, or nothing if it is anything but one bucket.
bucket_owner() { yq -N ea '[.] | select(length == 1) | .[0] | select(.kind == "StoredBucket" and .metadata.namespace == "stonekey-buckets") | .metadata.labels."stonekey.xyz/tenant"'; }

# Every staged change must be a regular file the renderer writes for this tenant, outside production or in this region.
check_paths() { # [region]
  local ns="${repository/\//--}" n='[a-z0-9-]+' tab=$'\t' own changes bad
  own="deploy/clusters/(_hub/$n/tenants/$ns/(_tenant|$n/_owners|$n/$n/$n)\.yaml|$n/$n/$n/$n/(_cluster/tenants/$ns/(_tenant|$n)\.yaml|$repository/$n/(workload\.yaml|RENDER_INFO|claims/[^/]+\.yaml))|$n/$n/$n/_buckets/$n\.yaml)"
  changes="$(git diff --cached --raw --no-renames)"
  bad="$(grep -Ev "^:[0-7]+ (100644|000000) [^$tab]+$tab$own\$" <<<"$changes" || true
    if [ -n "${1:-}" ]; then staged out "$1" --name-only; else staged in "" --name-only; fi)"
  [ -z "$bad" ] || die "not allowed for $repository: $bad"
  # A bucket's file isn't in the tenant's own folder, and gives its owner access. So it must have been this tenant's already,
  # or have the name that only this tenant's claim can get.
  local path file provider env region
  while read -r path; do
    IFS=/ read -r _ _ provider env region _ file <<<"$path"
    if git cat-file -e "HEAD:$path" 2>/dev/null; then [ "$(git show "HEAD:$path" | bucket_owner)" = "$ns" ] || die "not allowed for $repository: $path is another tenant's"; fi
    git cat-file -e ":$path" 2>/dev/null || continue
    [ "$(git show ":$path" | bucket_owner)" = "$ns" ] && { git cat-file -e "HEAD:$path" 2>/dev/null ||
      [ "$file" = "$(bucket_id "$provider" "$env" "$region" "$ns" "$(git show ":$path" | yq '.metadata.labels."stonekey.xyz/logical-name"')").yaml" ]; } ||
      die "not allowed for $repository: $path is not its bucket"
  done < <(git diff --cached --name-only --no-renames | grep '/_buckets/' || true)
  # The renderer leaves out what is locked. This catches a lock added since then.
  local lock
  while read -r path; do
    lock="$(lock_over "$repo/deploy" "${path#deploy/}")"
    [ -z "$lock" ] || die "locked since the render, at $lock ($(cat "deploy/$lock")); run the delivery again"
  done < <(git diff --cached --name-only --no-renames)
}

# A deploy that a LOCK held back in part is a failed run, once the rest is deployed.
finish() { # <patch> <message>
  echo "$2"; [ ! -s "$1.held" ] || { cat "$1.held" >&2; exit 1; }; exit 0
}

copy() { # <patch> [region]
  [ -s "$1" ] || finish "$1" "nothing changed"
  # The branch can move before the push: start again from its newest commit, never force.
  for _ in 1 2 3 4 5; do
    newest
    git apply --index --whitespace=nowarn "$1" || die "deploy/ changed since the render; run the delivery again"
    check_paths "${2:-}"
    git -c user.name="$BOT_NAME" -c user.email="$BOT_EMAIL" commit -q -m "chore: deploy $repository${2:+ to production in $2}" \
      -m "Source: $repository@$SOURCE_SHA
Checks: passed${RUN_URL:+ ($RUN_URL)}"
    if git push -q origin HEAD:refs/heads/$BRANCH; then finish "$1" "deployed $repository@$SOURCE_SHA${2:+ to production in $2}"; fi
  done
  die "could not push to $BRANCH"
}

# Argo CD has this commit, or a newer one, and is happy with the service's setup, workload and claims on each cluster.
# Says what it waits for.
happy() { # <service> <env> [region]
  local ns="${repository/\//--}" dir cluster apps found=""
  git fetch -q origin "$BRANCH" 2>/dev/null || true   # Argo CD can be ahead of us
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

tree="$repo/deploy"
[ -e "$repo/.git" ] || newest
# shortcut: a renamed repository is refused by copy, look the first name up by ID when tenants are other repositories.
repository="$(tr '[:upper:]' '[:lower:]' <<<"${REPOSITORY:?}")"
case "${1:-}" in
  render) render "${2:?service folder}" "${3:?patch file}" ;;
  copy) cd "$repo"; copy "${2:?patch file}" ;;
  rollout) cd "$repo"; rollout "${2:?patch file}" ;;
  *) die "usage: $0 render <service-dir> <patch> | copy <patch> | rollout <patch>" ;;
esac
