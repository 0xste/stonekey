#!/usr/bin/env bash
# Check one capability without a cluster (docs/platform/capabilities.md). Writes nothing.
#
#   check.sh <name>        (make check-capability NAME=<name>)
#
#   1. The form, capabilities/<name>/capability.yaml, is complete, and what it says is there is there.
#   2. The examples are valid, and what a tenant would get from them is made for every platform it names.
#   3. That is no more than the form declares: the kinds of objects, and the rights.
#   4. Every setting does something on every platform.
#
# Requires: helm, yq (v4), kubeconform (no download: it only uses our own schemas)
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
if ! out="$(kubeconform -schema-location "$infra/platform/capabilities/capability.schema.json" "$form" 2>&1)"; then
  out="${out#*"#' "}"; bad "capability.yaml:${out//- at /$'\n'          at }"; finish
fi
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

# --- The examples ---
dir="$infra/capabilities/$name"; definition="$dir/definition.yaml"
for f in definition.yaml examples/smallest.yaml examples/everything.yaml; do [ -f "$dir/$f" ] || bad "no $f"; done
finish
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
# shellcheck source=../render/shared.sh
. "$infra/platform/render/shared.sh" # claim_schemas
claim_schemas "$work/schemas"
kubeconform -schema-location "$work/schemas/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" "$dir"/examples/*.yaml >"$work/log" 2>&1 || bad "$(cat "$work/log")"
kind="$(yq '.spec.names.kind' "$definition")"
[ -z "$(K="$kind" yq -N 'select(.kind != strenv(K)) | .kind' "$dir"/examples/*.yaml)" ] || bad "examples/: want only $kind"
finish

# Each setting is the path of a field, such as lifecycle.retentionDays. A list is one setting. To see what one does, the
# renderer also gets a claim without it. Their names are no ordinary words, as they are replaced below.
svc="$work/svc" gitops="$work/gitops" settings=()
mkdir "$svc"; cp -R "$infra/tenant/example-service/catalog-info.yaml" "$infra/tenant/example-service/deploy" "$svc/"
find "$svc/deploy" -type d -name claims -prune -exec rm -rf {} +
claims="$svc/deploy/base/claims"; mkdir "$claims"
for e in smallest everything; do E="example-$e" yq '.metadata.name = strenv(E)' "$dir/examples/$e.yaml" >"$claims/example-$e.yaml"; done
while IFS= read -r s; do
  settings+=("$s"); at=".spec.\"${s//./\".\"}\""; f="$claims/example-everything-without-${#settings[@]}.yaml"
  yq -e "$at != null" "$claims/example-everything.yaml" >/dev/null 2>&1 || { bad "examples/everything.yaml doesn't set spec.$s"; continue; }
  N="$(basename "$f" .yaml)" yq ".metadata.name = strenv(N) | del($at)" <"$claims/example-everything.yaml" >"$f"
  # shortcut: a required setting can't be left out, so nothing checks that it does something. Try another value when a capability has one.
  kubeconform -schema-location "$work/schemas/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" "$f" >/dev/null 2>&1 || rm "$f"
done < <(yq '.spec.versions[] | select(.referenceable) | .schema.openAPIV3Schema.properties.spec | .. | select(tag == "!!map" and has("type") and (has("properties") | not)) | path | join(".")' "$definition" |
  sed -n 's/.*\.openAPIV3Schema\.properties\.spec\.properties\.//p' | grep -E '^[^.]+(\.properties\.[^.]+)*$' | sed 's/\.properties\./\./g')
finish
GITOPS_MODE=monorepo GITOPS_DIR="$gitops" "$infra/platform/render/stonekey-render.sh" "$svc" >"$work/log" 2>&1 || { bad "examples/: the renderer refuses them: $(grep '^error' "$work/log" || cat "$work/log")"; finish; }

# What the renderer wrote for the hub, one folder for each claim: the claim, and what is behind it. One cluster of each sort.
logical() { yq -N 'filename + "	" + .metadata.labels."stonekey.xyz/logical-name"' "$@"; }
rendered=" "
while IFS=' ' read -r cluster provider storage env; do
  P="$provider" yq -e '.platforms | has(strenv(P))' "$form" >/dev/null 2>&1 || continue
  [[ "$rendered" != *" $provider/$storage/$env "* ]] || continue
  at=("$gitops"/clusters/*/*/*/"$cluster"/*/*/*/claims/*.yaml); [ "${#at[@]}" -gt 0 ] || continue
  rendered+="$provider/$storage/$env "
  while IFS=$'\t' read -r f l; do mkdir -p "$work/xrs/$cluster/$l"; cp "$f" "$work/xrs/$cluster/$l/claim.yaml"; done < <(logical "${at[@]}")
  behind=("${at[0]%"/$cluster/"*}"/_*/*.yaml); [ "${#behind[@]}" -gt 0 ] || continue
  while IFS=$'\t' read -r f l; do cp "$f" "$work/xrs/$cluster/$l/$(basename "$(dirname "$f")").yaml"; done < <(logical "${behind[@]}")
done < <(yq '.clusters[] | select((.role // "workload") == "workload") | [.cluster, .provider, .storage, .env] | join(" ")' "$infra/platform/inventory/clusters.yaml")
for p in $(yq '.platforms | keys | .[]' "$form"); do [[ "$rendered" == *" $p/"* ]] || bad "the examples reach no cluster on $p"; done
finish
"$infra/platform/capabilities/compose.sh" "$dir" "$work" >"$work/log" 2>&1 || { bad "$(cat "$work/log")"; finish; }

# The same text for every cluster and claim: names become what they stand for, such as <cluster> or <StoredBucket>.
for d in "$work"/xrs/*/*/; do
  d="${d%/}"; case="${d#"$work/xrs/"}"; mkdir -p "$work/plain/${case%/*}"
  { yq -N '.metadata | .name + " " + (parent | .kind)' "$d"/*.yaml
    yq '.metadata as $m | ($m.labels."stonekey.xyz/cluster" + " cluster", $m.labels."stonekey.xyz/service" + " service", $m.labels."stonekey.xyz/logical-name" + " name", $m.namespace + " tenant")' "$d/claim.yaml"
    yq '.data | (.projectID, .projectNumber) | select(.) | . + " " + key' "$work/envs/${case%/*}.yaml"
  } | awk '{ print length($1), $0 }' | sort -rn | awk 'NF == 3 { gsub(/\./, "\\.", $2); print "s#" $2 "#<" $3 ">#g" }' >"$work/names"
  for f in "$work/made/$case"/*.yaml; do echo "---"; sed '/^# Source: /d' "$f"; done | sed -f "$work/names" >"$work/plain/$case.yaml"
done
plain=("$work"/plain/*/example-{smallest,everything}.yaml)
echo "  ok    the examples are valid, and rendered on:$(printf '%s' "${rendered% }")"

# --- Only what it declares ---
compare() { # <field in the form> <file with "what it made<TAB>file">
  local what
  while IFS= read -r what; do
    bad "$1: it makes '$what', which capability.yaml doesn't declare ($(W="$what" awk -F'\t' '$1 == ENVIRON["W"] { n = split($2, p, "/"); print p[n-1]; exit }' "$2"))"
  done < <(comm -23 <(cut -f1 "$2" | sort -u) <(yq ".$1[]" "$form" | sort -u))
  while IFS= read -r what; do bad "$1: capability.yaml declares '$what', but no example makes it"; done < <(comm -13 <(cut -f1 "$2" | sort -u) <(yq ".$1[]" "$form" | sort -u))
}
yq -N 'select(.kind) | (., .spec.forProvider.manifest | select(.)) | .apiVersion + " " + .kind + "	" + filename' "${plain[@]}" >"$work/makes"
compare makes "$work/makes"
# The examples don't take every branch of a template, so read its text for kinds too.
{ yq ".makes[] | sub(\"^.* \", \"\")" "$form"; yq '.spec.names.kind' "$dir"/{,*/}definition.yaml; printf '%s\n' ExtraResources ClusterProviderConfig; } | sort -u >"$work/known"
hidden="$(cat "$work"/templates/* | sed -nE 's/^[[:space:]-]*kind:[[:space:]]*//p' | sed 's/[[:space:]]*#.*//' | sort -u | comm -23 - "$work/known" | paste -sd, -)"
[ -z "$hidden" ] || bad "makes: a composition mentions a kind that capability.yaml doesn't declare: $hidden"
elsewhere="$(yq -N '.spec.forProvider.manifest | select(. != null) | select(.metadata.namespace != "<tenant>") | .kind + " " + .metadata.name' "${plain[@]}" | sort -u)"
[ -z "$elsewhere" ] || bad "it writes outside the tenant's namespace: $elsewhere"
# Rights are read from the two kinds below. Anything else that looks like it gives some, or that hides what it makes, is refused
# until this check can read it. So is a condition: it would get lost here, and could be dropped without anyone noticing.
role='(.apiVersion == "iam.aws.m.upbound.io/*" and .kind == "RolePolicy")' member='(.apiVersion == "storage.gcp.m.upbound.io/*" and .kind == "BucketIAMMember")'
statements='(.spec.forProvider.policy | from_json | [.Statement] | flatten | .[])'
{ yq -N "select($role) | filename as \$f | (.spec.forProvider.roleRef.name // \"?\") as \$who | $statements | ([.Resource] | flatten) as \$on | [.Action] | flatten | .[] | . as \$do
    | \$on[] | \$who + \": \" + \$do + \" on \" + . + \"	\" + \$f" "${plain[@]}"
  yq -N "select($member) | filename as \$f | .spec.forProvider | .member + \": \" + .role + \" on \" + .bucket + \"	\" + \$f" "${plain[@]}"
} >"$work/rights"
compare rights "$work/rights"
unread="$({ yq -N "select($role) | $statements | [.Effect, (keys - [\"Sid\", \"Effect\", \"Action\", \"Resource\"] | .[])] | join(\" \")" "${plain[@]}" | { grep -vxE '(Allow)?' || true; } | sed 's/^/RolePolicy with /'
  yq -N "select($member) | select(.spec.forProvider | has(\"condition\")) | .kind + \" with a condition\"" "${plain[@]}"
  yq -N "select(.kind) | select(($role or $member) | not) | (., .spec.forProvider.manifest | select(.)) | select((.kind | test(\"Policy|IAM|Role|Grant|A[Cc][Ll]|Permission|Binding|Member|User|AccessKey|Release|Workspace\"))
    or (.spec.forProvider // {} | keys | map(select(test(\"^(policy|assumeRolePolicy|role|roleArn|members?|acl|grants?|permissions?)\$\"))) | length > 0)) | .kind" "${plain[@]}"; } | sort -u | paste -sd, -)"
[ -z "$unread" ] || bad "rights: this check can't read what these give, so the maintainers have to extend it first: $unread"

# --- Uniform: a setting works everywhere, or isn't offered ---
i=0
for s in ${settings[@]+"${settings[@]}"}; do
  i=$((i + 1)); nothing=""
  for f in "$work"/plain/*/"example-everything-without-$i.yaml"; do
    ! cmp -s "$f" "${f%-without-*}.yaml" || nothing+=" $(basename "$(dirname "$f")")"
  done
  [ -z "$nothing" ] || bad "spec.$s changes nothing on:$nothing"
done
finish
echo "  ok    it makes what it declares, and every setting works on every platform"
echo "capability $name: good"
