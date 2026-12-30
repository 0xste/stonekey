#!/usr/bin/env bash
# Check one capability without a cluster (docs/platform/capabilities.md). Writes nothing.
#
#   check.sh <name>        (make check-capability NAME=<name>)
#
# The form, capabilities/<name>/capability.yaml, is complete, and what it says is there is there.
#
# Requires: yq (v4), kubeconform (no download: it only uses the schema next to this file)
set -euo pipefail
shopt -s nullglob

infra="$(cd "$(dirname "$0")/../.." && pwd)"
name="${1:-}"
[[ "$name" =~ ^[a-z][a-z0-9-]*$ ]] || { echo "usage: $0 <name of a folder in capabilities/>" >&2; exit 2; }
form="$infra/capabilities/$name/capability.yaml"
failed=0
bad() { echo "  FAIL  $*"; failed=1; }
finish() { [ "$failed" = 0 ] || { echo "capability $name: not good yet"; exit 1; }; }

[ -f "$form" ] || { echo "error: no capabilities/$name/capability.yaml" >&2; exit 1; }

# --- The form ---
if ! out="$(kubeconform -schema-location "$infra/platform/capabilities/capability.schema.json" "$form" 2>&1)"; then bad "capability.yaml: $out"; finish; fi
[ "$(yq '.metadata.name' "$form")" = "$name" ] || bad "capability.yaml: metadata.name must be the folder's name, $name"
for p in $(yq '.platforms | keys | .[]' "$form"); do
  P="$p" yq -e '.clusters[] | select((.role // "workload") == "workload" and .provider == strenv(P))' "$infra/platform/inventory/clusters.yaml" >/dev/null 2>&1 ||
    bad "capability.yaml: platform '$p' has no cluster in the inventory"
done
# An answer's check has to exist, or renaming a test would leave a promise that nothing proves.
while IFS=$'\t' read -r q file text; do
  case "/$file/" in */../*) file=/dev/null ;; esac
  { [ -f "$infra/$file" ] && grep -qF -- "$text" "$infra/$file"; } || bad "capability.yaml: answers.$q: no check '$text' in $file"
done < <(yq '.answers | to_entries | .[] | select(.value.check) | .key + "	" + .value.check.file + "	" + .value.check.name' "$form")
open="$(yq '.answers | to_entries | map(select(.value.notProven) | .key) | join(", ")' "$form")"
[ "$(yq '.stage' "$form")" != stable ] || [ -z "$open" ] || bad "capability.yaml: it can't be stable, as this isn't proven yet: $open"
finish
echo "  ok    the form is complete"
[ -z "$open" ] || echo "  note  not proven yet, so it can't be stable: $open"
echo "capability $name: good"
