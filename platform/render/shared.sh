# shellcheck shell=bash
# What more than one platform script needs. Sourced, never run:
#   commit_as_bot <repo> <message>, bucket_id <provider> <env> <region> <namespace> <claim>, claim_schemas <folder>
BOT_NAME="stonekey-bot"
BOT_EMAIL="stonekey-bot@stonekey.local"

commit_as_bot() {
  local repo="$1" msg="$2"
  git -C "$repo" add -A
  if git -C "$repo" diff --cached --quiet; then
    echo "gitops: no changes"
    return 0
  fi
  git -C "$repo" -c user.name="$BOT_NAME" -c user.email="$BOT_EMAIL" commit -q -m "$msg"
  echo "gitops: committed $(git -C "$repo" rev-parse --short HEAD) - $msg"
}

# The real name of a tenant's bucket, and its ID on the hub. The cluster is not in it, so moving a service doesn't replace it.
# Bucket names are shared by the whole world, so a hash keeps providers, environments, regions and long names apart. "google", "goog"
# and the other prefixes are reserved by GCS or S3.
bucket_id() { # <provider> <env> <logical region> <namespace> <claim>
  local p
  p="$(printf '%s-%s' "$4" "$5" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9-]+/-/g; s/-{2,}/-/g; s/google/ggl/g; s/^(xn--|sthree|amzn-s3-demo-|goog)/sk-\1/')"
  echo "$(cut -c1-54 <<<"$p" | sed -E 's/-+$//')-$(printf '%s/%s/%s/%s/%s' "$@" | openssl dgst -sha256 -r | cut -c1-8)"
}

# A JSON schema for every claim API, <kind>_<version>.json, for kubeconform.
claim_schemas() { # <folder>
  local api kind v root; root="$(dirname "${BASH_SOURCE[0]}")/../.."
  mkdir -p "$1"
  for api in "$root"/claims/*/definition.yaml; do
    [ -f "$api" ] || continue
    kind="$(yq '.spec.names.kind | downcase' "$api")"
    for v in $(yq '.spec.versions[] | select(.served) | .name' "$api"); do
      V="$v" yq -o=json '.spec.versions[] | select(.name == strenv(V)) | .schema.openAPIV3Schema
        | (.properties.spec | .. | select(tag == "!!map" and .type == "object" and has("properties"))).additionalProperties = false
        | .properties.spec.properties.crossplane = {}' "$api" >"$1/${kind}_$v.json"
    done
  done
}
