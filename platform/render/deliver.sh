#!/usr/bin/env bash
# Deliver a service to deploy/ in this repo, everywhere but production (docs/platform/tenant-delivery.md).
# Two steps, so the one that reads tenant input has no write credential (.github/workflows/deliver.yml):
#
#   deliver.sh render <service-dir> <patch>   check it, render it, and save the change to deploy/ as a patch
#   deliver.sh copy <patch>                   refuse anything but the tenant's own files, then push to main
#
# <patch> is an absolute path.
# Env: REPOSITORY (<org>/<repo>) and REPOSITORY_ID of the tenant; copy also needs SOURCE_SHA.
set -euo pipefail

infra="$(cd "$(dirname "$0")/../.." && pwd)"
die() { echo "error: $*" >&2; exit 1; }

render() { # <service-dir> <patch>
  "$infra/platform/render/validate.sh" "$1"
  # Real providers with a cluster outside production.
  PROVIDERS="$(yq '[.clusters[] | select(.provider != "kind" and (.env // "production") != "production") | .provider]
    | unique | join(" ")' "$infra/platform/inventory/clusters.yaml")"
  [ -n "$PROVIDERS" ] || die "the inventory has no real cluster outside production"
  PROVIDERS="$PROVIDERS" GITOPS_MODE=monorepo GITOPS_DIR="$infra/deploy" "$infra/platform/render/stonekey-render.sh" "$1"
  git -C "$infra" add -A -- deploy ':(exclude,glob)deploy/clusters/*/production/**' \
    ':(exclude,glob)deploy/clusters/*/_hub/tenants/*/*/production/**'
  git -C "$infra" diff --cached --binary --no-renames >"$2"
}

# Every staged change must be a regular file the renderer writes for this tenant, outside production.
check_paths() {
  local ns="${repository/\//--}" n='[a-z0-9-]+' tab=$'\t' own changes bad
  own="deploy/clusters/$n/(_hub/tenants/$ns(/$n/$n/$n)?\.yaml|$n/$n/$n/(_cluster/tenants/$ns(/$n)?\.yaml|$repository/$n/(workload\.yaml|RENDER_INFO|claims/[^/]+\.yaml)))"
  changes="$(git diff --cached --raw --no-renames)"
  bad="$(grep -Ev "^:[0-7]+ (100644|000000) [^$tab]+$tab$own\$" <<<"$changes" || true
    grep -E "${tab}deploy/clusters/[^/]+/(_hub/tenants/[^/]+/[^/]+/)?production/" <<<"$changes" || true)"
  [ -z "$bad" ] || die "not allowed for $repository: $bad"
}

copy() { # <patch>
  [ -s "$1" ] || { echo "nothing changed"; exit 0; }
  # shortcut: a renamed repository is refused here, look the first name up by ID when tenants are other repositories.
  repository="$(tr '[:upper:]' '[:lower:]' <<<"$REPOSITORY")"
  # shellcheck source=../../local/scripts/gitops-init.sh
  . "$infra/local/scripts/gitops-init.sh"   # BOT_NAME, BOT_EMAIL
  cd "$infra"
  # main can move before the push: start again from the new main, never force.
  for _ in 1 2 3 4 5; do
    git fetch -q origin main
    git checkout -q --detach FETCH_HEAD
    git apply --index --whitespace=nowarn "$1" || die "deploy/ changed since the render; run the delivery again"
    check_paths
    git -c user.name="$BOT_NAME" -c user.email="$BOT_EMAIL" commit -q -m "chore: deploy $repository" \
      -m "Source: $repository@$SOURCE_SHA
Checks: passed${RUN_URL:+ ($RUN_URL)}"
    if git push -q origin HEAD:refs/heads/main; then echo "deployed $repository@$SOURCE_SHA"; exit 0; fi
  done
  die "could not push to main"
}

case "${1:-}" in
  render) render "${2:?service folder}" "${3:?patch file}" ;;
  copy) copy "${2:?patch file}" ;;
  *) die "usage: $0 render <service-dir> <patch> | copy <patch>" ;;
esac
