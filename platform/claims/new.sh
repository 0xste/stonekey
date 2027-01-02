#!/usr/bin/env bash
# Start a kind of claim: its form, with every answer open, so check.sh fails until they are filled in.
#
#   new.sh <name>        (make claim NAME=<name>)
set -euo pipefail
infra="$(cd "$(dirname "$0")/../.." && pwd)"
name="${1:-}"
[[ "$name" =~ ^[a-z][a-z0-9-]*$ ]] || { echo "usage: $0 <name>, in lowercase letters, digits and dashes" >&2; exit 2; }
dir="$infra/claims/$name"
[ ! -e "$dir" ] || { echo "error: claims/$name is already there" >&2; exit 1; }
mkdir -p "$dir"
cat >"$dir/form.yaml" <<YAML
# The form: docs/platform/claims.md. Checked by \`make check-claim NAME=$name\`. claims/bucket/ is an example.
apiVersion: platform.stonekey.xyz/v1alpha1
kind: ClaimForm
metadata:
  name: $name
stage: experimental
# Why production refuses it. Teams read this, as a sentence.
notInProduction: ""
owners: []
# <provider>: { buildsOn: platform | managed service | graduated CNCF project | other project, what: ..., why: ... }
platforms: {}
# What a tenant gets on one platform and not on another. [] if nothing.
differences: []
# Every kind of object its compositions make: <apiVersion> <kind>
makes: []
# Every right they give: "<who>: <right> on <what>". The check says how it reads them. [] if none.
rights: []
# Each is one of:
#   { supported: ..., check: { file: ..., name: ... } }   the file, and the name of the check in it that proves it
#   { notApplicable: ... }                                the reason, for tenants to read
#   { notProven: ... }                                    what is missing. Not in a stable kind of claim
answers:
  # Can one tenant see, change, slow down or fill up another's?
  isolation: {}
  # Who can use it, with which rights, over what connection? Are there stored keys?
  security: {}
  # Which control does it meet, and where is the evidence?
  compliance: {}
  # How much can be lost, and how long until it is back?
  recovery: {}
  # What happens when a region is lost, and may data leave its region?
  geo: {}
  # What happens to the data when the claim, or the whole kind, goes?
  removal: {}
  # What makes it expensive, and what is the limit?
  cost: {}
YAML
echo "claims/$name/form.yaml: fill it in, then add definition.yaml, a composition for each platform, examples/smallest.yaml and examples/everything.yaml"
echo "after every change: make check-claim NAME=$name"
