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
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
mkdir "$work/base" "$work/old" "$work/new"
render() { # <repository> <GitOps folder>
  GITOPS_MODE=monorepo GITOPS_DIR="$2" "$1/platform/render/stonekey-render.sh" "$1/${svc#"$infra/"}" >"$work/log" 2>&1
}
git -C "$infra" archive "$base" | tar -x -C "$work/base"
if [ -d "$work/base/${svc#"$infra/"}" ]; then
  render "$work/base" "$work/old" || { cat "$work/log" >&2; echo "error: $base itself doesn't render" >&2; exit 2; }
fi
# On top of the old output, as in a real delivery: that is how the renderer sees what Kubernetes would refuse.
cp -R "$work/old/." "$work/new/"
render "$infra" "$work/new" || { printf '**Stonekey: refused** ⛔️\n\n~~~~\n%s\n~~~~\n' "$(grep -vE '^(rendered|note:|$)' "$work/log" | tail -15)"; exit 1; }
"$infra/platform/render/review-change.py" "$work/old" "$work/new"
