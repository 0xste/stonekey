#!/usr/bin/env bash
# Render this service into the synced GitOps tree for every environment.
# It's a thin wrapper, the same as calling the shared render-and-publish workflow from a service repo.
# The platform owns the logic (chart, target overlays, placement): platform/render/stonekey-render.sh at the
# monorepo root. A tenant repo outside the monorepo sets STONEKEY_ROOT to a checkout of it.
#
#   scripts/render.sh                       # all envs, kind + real (eks, gke, rke2) clusters
#   PROVIDERS=kind scripts/render.sh        # only what the local KIND clusters sync
#   CHART_REF=v0.2.0 CHART_REPO=<git url> scripts/render.sh   # pin the chart to a git ref
#   CHART_DIR=/path/to/tenant/chart scripts/render.sh       # try another chart checkout
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
STONEKEY_ROOT="${STONEKEY_ROOT:-$(cd "$repo/../.." && pwd)}"
[ -x "$STONEKEY_ROOT/platform/render/stonekey-render.sh" ] \
  || { echo "error: platform monorepo not found at $STONEKEY_ROOT (set STONEKEY_ROOT)" >&2; exit 1; }
exec "$STONEKEY_ROOT/platform/render/stonekey-render.sh" "$repo"
