#!/usr/bin/env bash
# What a change really does to a service, on every cluster, and how risky it is (docs/platform/change-review.md). Deploys nothing.
# Renders the service twice, as it is at <base> and as it is here. So it shows a change of the service and one of the chart alike.
#
#   review-change.sh <service-dir> [<base>]      <base>: a git ref of this repository, default origin/main
#
# Exit 1: the change is refused. A high risk isn't an error.
set -euo pipefail
infra="$(cd "$(dirname "$0")/../.." && pwd)"
svc="$(cd "${1:?usage: $0 <service-dir> [<base>]}" && pwd)"; base="${2:-origin/main}"
work="$(mktemp -d)"; trap 'git -C "$infra" worktree remove --force "$work/base" 2>/dev/null || true; rm -rf "$work"' EXIT
mkdir "$work/old" "$work/new"
render() { # <repository> <GitOps folder>
  GITOPS_MODE=monorepo GITOPS_DIR="$2" "$1/platform/render/stonekey-render.sh" "$1/${svc#"$infra/"}" >"$work/log" 2>&1
}
git -C "$infra" worktree add -q --detach "$work/base" "$base" # with the tags, for a service on an older chart
if [ -d "$work/base/${svc#"$infra/"}" ]; then
  render "$work/base" "$work/old" || { cat "$work/log" >&2; echo "error: $base itself doesn't render" >&2; exit 2; }
fi
# On top of the old output, as in a real delivery: that is how the renderer sees what Kubernetes would refuse.
cp -R "$work/old/." "$work/new/"
render "$infra" "$work/new" || { printf '**Stonekey: refused** ⛔️\n\n~~~~\n%s\n~~~~\n' "$(grep -vE '^(rendered|note:|$)' "$work/log" | tail -15)"; exit 1; }

# On the version each cluster runs, and on the next one. Also when nothing changed: an API can be on its way out.
runs="$(awk '/^versions=/ { sub(/.*:-/, ""); print $1 }' "$infra/platform/render/check-schemas.sh")"
next="$(awk '/^versions=/ { sub(/.*:-/, ""); sub(/}.*/, ""); print $NF }' "$infra/platform/render/check-schemas.sh")"
fits() { KUBE_VERSIONS="$1" "$infra/platform/render/check-schemas.sh" "${@:2}" >"$work/log" 2>&1; } # <version> <file>...
problem() { grep -vE '^(Summary|error):' "$work/log" | sed "s#$work/new/clusters/##" | sort -u | head -5; }
: >"$work/versions"
while IFS= read -r f; do
  c="$(cut -d/ -f4 <<<"${f#"$work/new/clusters/"}")"
  echo "$(C="$c" yq '.clusters[] | select(.cluster == strenv(C)) | .kubernetes // ""' "${INVENTORY:-$infra/platform/inventory/clusters.yaml}" | grep . || echo "$runs") $f" >>"$work/versions"
done < <(find "$work/new/clusters" -name workload.yaml | sort)
all=()
for v in $(cut -d' ' -f1 "$work/versions" | sort -u); do
  files=(); while IFS= read -r f; do files+=("$f"); done < <(awk -v v="$v" '$1 == v { print $2 }' "$work/versions")
  fits "$v" "${files[@]}" || { printf '**Stonekey: refused** ⛔️\n\nNot valid on Kubernetes %s, which runs now:\n~~~~\n%s\n~~~~\n' "$v" "$(problem)"; exit 1; }
  all+=("${files[@]}")
done
warning=""
fits "$next" "${all[@]}" || warning="Works now, but not on Kubernetes $next, which is next:"$'\n~~~~\n'"$(problem)"$'\n~~~~'

"$infra/platform/render/review-change.py" "$work/old" "$work/new" "$warning"
