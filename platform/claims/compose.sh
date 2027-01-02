#!/usr/bin/env bash
# What the compositions of a kind of claim make, in a second and without a container or a cluster. For check.sh.
#
#   compose.sh <folder with compositions> <work folder>
#
# Reads  <work>/xrs/<cluster>/<case>/<file>.yaml the objects on the hub, one in each file. Those of one case find each other
# Writes <work>/made/<cluster>/<case>/<file>.yaml what their composition makes
#
# Our compositions are Go templates, so Helm can fill them in. Crossplane does that in containers, which is slower:
# `make test-crossplane` does, and check.bats compares the two. A template that uses one of the function's own helpers
# (https://github.com/crossplane-contrib/function-go-templating#additional-functions) fails here.
#
# Requires: yq (v4), helm
set -euo pipefail
shopt -s nullglob

src="$(cd "${1:?usage: $0 <folder with compositions> <work folder>}" && pwd)"
export W; W="$(cd "${2:?usage: $0 <folder with compositions> <work folder>}" && pwd)"
die() { echo "error: $*" >&2; exit 1; }
chart="$W/chart"; rm -rf "$chart" "$W/made" "$W/envs"; mkdir -p "$chart/templates" "$W/templates"
printf 'apiVersion: v2\nname: made\nversion: 0.0.0\n' >"$chart/Chart.yaml"

# What the platform knows about each cluster.
"$(dirname "$0")/../render/publish-platform.sh" --environments "$W/envs" >&2
for f in "$W"/envs/*.yaml; do yq -i 'select(.kind == "EnvironmentConfig")' "$f"; done

# Each composition as a template. Another function could make something this script doesn't see, so it is refused.
: >"$W/compositions.tsv"; n=0
while IFS= read -r f; do
  bad="$(yq '.spec.pipeline[].functionRef.name | select(test("^function-(environment-configs|go-templating|auto-ready)$") | not)' "$f")"
  [ -z "$bad" ] || die "${f#"$src/"}: the check can't see what $bad makes"
  [ "$(yq '[.spec.pipeline[] | select(.functionRef.name == "function-go-templating" and .input.source == "Inline")] | length' "$f")" = 1 ] &&
    [ "$(yq '[.spec.pipeline[] | select(.functionRef.name == "function-go-templating")] | length' "$f")" = 1 ] || die "${f#"$src/"}: want one template, inline"
  n=$((n + 1)); yq '.spec.pipeline[] | select(.functionRef.name == "function-go-templating") | .input.inline.template' "$f" >"$W/templates/$n"
  # Only a composition that asks for the cluster's environment gets it.
  env="$(yq '[.spec.pipeline[] | select(.functionRef.name == "function-environment-configs")] | length' "$f")"
  yq '[.spec.compositeTypeRef.apiVersion + "/" + .spec.compositeTypeRef.kind, "'"$n $env"'", "," + (.metadata.labels // {} | to_entries | map(.key + "=" + .value) | join(",")) + ","] | join("	")' "$f" >>"$W/compositions.tsv"
done < <(find "$src" -name 'composition*.yaml' | sort)

find "$src" -name definition.yaml -exec yq -N '.spec.group + "/" + .spec.versions[].name + "/" + .spec.names.kind' {} + >"$W/defined"

xrs=("$W"/xrs/*/*/*.yaml)
[ "${#xrs[@]}" -gt 0 ] || die "no objects in $W/xrs"
id() { sed "s#^$W/xrs/##; s#/#__#g; s#\.yaml\$##"; }
# The composition Crossplane would pick: of that kind, with every label the object asks for.
while IFS=$'\t' read -r f kind labels; do
  found=()
  while IFS=$'\t' read -r ckind number clabels; do
    [ "$ckind" = "$kind" ] || continue
    for l in $labels; do [[ "$clabels" == *",$l,"* ]] || continue 2; done
    found+=("$number")
  done <"$W/compositions.tsv"
  # What the platform makes for more than this claim has its composition, and its tests, elsewhere. Here it counts as it is: what the claim asked it for.
  i="$(id <<<"$f")"
  [ "${#found[@]}" != 0 ] || grep -qxF "$kind" "$W/defined" || { mkdir -p "$W/made/$(dirname "${i//__//}")"; yq 'del(.metadata.labels, .metadata.annotations)' "$f" >"$W/made/${i//__//}.yaml"; continue; }
  [ "${#found[@]}" = 1 ] || die "$(id <<<"$f"): ${#found[@]} compositions for $kind with $labels, want 1"
  values="index .Values \"$i\""; [ "${found[0]#* }" != 0 ] || values="omit ($values) \"context\""
  { echo "{{- with $values }}"; cat "$W/templates/${found[0]% *}"; echo "{{- end }}"; } >"$chart/templates/$i.yaml"
done < <(yq -N '[filename, .apiVersion + "/" + .kind, (.spec.crossplane.compositionSelector.matchLabels // {} | to_entries | map(.key + "=" + .value) | join(" "))] | join("	")' "${xrs[@]}")

fill() { rm -rf "$W/out"; helm template made "$chart" --output-dir "$W/out" >/dev/null || die "a template failed (above)"; }
yq -N -o=json -I=0 '{"key": (filename | sub("^" + strenv(W) + "/xrs/", "") | sub("\.yaml$", "") | sub("/", "__")), "value": {"observed": {"composite": {"resource": .}},
  "context": {"apiextensions.crossplane.io/environment": (load(strenv(W) + "/envs/" + (filename | split("/") | .[-3]) + ".yaml") | .data)}}}' "${xrs[@]}" |
  yq ea -p=json -o=yaml '[.] | from_entries' >"$chart/values.yaml"
fill
# A template can ask for other objects. Crossplane then runs it again, with what was found.
asks=0
for f in "$W"/out/made/templates/*.yaml; do
  q="$(yq -N -o=json -I=0 'select(.kind == "ExtraResources") | .requirements | to_entries | .[]' "$f")"; [ -n "$q" ] || continue
  asks=1; i="$(basename "$f" .yaml)"; case="${i%__*}"
  while IFS= read -r ask; do
    ASK="$ask" yq ea -o=json '(strenv(ASK) | from_json) as $a | [.] | map(select(.apiVersion == $a.value.apiVersion and .kind == $a.value.kind and .metadata.namespace == $a.value.namespace)
      | select(.metadata.labels as $l | $a.value.matchLabels | to_entries | map(select($l[.key] != .value)) | length == 0) | {"resource": .}) | {$a.key: {"items": .}}' "$W/xrs/${case/__//}"/*.yaml >"$W/found.json"
    I="$i" yq -i '.[strenv(I)].extraResources = (.[strenv(I)].extraResources // {}) * load(strenv(W) + "/found.json")' "$chart/values.yaml"
  done <<<"$q"
done
[ "$asks" = 0 ] || fill

# Leave out what isn't an object of its own: messages to the function, and the claim's own status.
for f in "$W"/out/made/templates/*.yaml; do
  i="$(basename "$f" .yaml)"; to="$W/made/${i//__//}.yaml"; mkdir -p "$(dirname "$to")"
  X="$W/xrs/${i//__//}.yaml" yq 'load(strenv(X)) as $x | select(. != null) | select(.apiVersion | test("^meta\.gotemplating\.fn\.crossplane\.io/") | not)
    | select(.apiVersion != $x.apiVersion or .kind != $x.kind or .metadata.annotations."gotemplating.fn.crossplane.io/composition-resource-name" != null)' "$f" >"$to"
done
