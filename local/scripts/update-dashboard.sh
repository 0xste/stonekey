#!/usr/bin/env bash
# Fetches a vendor's own dashboard again, for the version we now run, and records where it came from
# (platform/telemetry/dashboards/vendor/lock.yaml).
#   update-dashboard.sh <name> <the vendor's git tag>
set -euo pipefail
name="${1:?usage: update-dashboard.sh <name> <tag>}"; export V="${2:?usage: update-dashboard.sh <name> <tag>}" N="$name"
infra="$(cd "$(dirname "$0")/../.." && pwd)"; dir="$infra/platform/telemetry/dashboards/vendor"; lock="$dir/lock.yaml"
repo="$(yq '.[strenv(N)].repo // ""' "$lock")"; path="$(yq '.[strenv(N)].path // ""' "$lock")"
[ -n "$repo" ] && [ -n "$path" ] || { echo "error: $name isn't in $lock" >&2; exit 1; }
# A tag can be moved, a commit can't. An annotated tag's own ID comes first, and the commit's, with ^{}, last.
C="$(git ls-remote "https://github.com/$repo" "refs/tags/$V" "refs/tags/$V^{}" | tail -1 | cut -f1)"; export C
[ -n "$C" ] || { echo "error: $repo has no tag $V" >&2; exit 1; }
tmp="$(mktemp)"; trap 'rm -f "$tmp"' EXIT
curl -sfL -m 60 -o "$tmp" "https://raw.githubusercontent.com/$repo/$C/$path"
yq -p json -oy -e '.panels | length > 0' "$tmp" >/dev/null || { echo "error: not a dashboard: $repo/$path" >&2; exit 1; }
H="$({ shasum -a 256 "$tmp" 2>/dev/null || sha256sum "$tmp"; } | cut -d' ' -f1)"; export H
R="$(yq '.. | select(tag == "!!map" and has("chart") and has("targetRevision")) | .targetRevision' "$infra/platform/hub/addons/$name.yaml" | head -1)"; export R
cat "$tmp" >"$dir/$name.json"
yq -i '.[strenv(N)] |= (.version = strenv(V) | .chart = strenv(R) | .commit = strenv(C) | .sha256 = strenv(H))' "$lock"
echo "$name $V ($C)"
