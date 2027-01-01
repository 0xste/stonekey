# shellcheck shell=bash
# What more than one platform script needs. Sourced, never run:
#   PLATFORM_REPO, DEPLOY_REPO, BUILD_ISSUER, BUILD_WORKFLOW, commit_as_bot <repo> <message>, lock_over <gitops dir> <path>, bucket_id <provider> <env> <region> <namespace> <claim>, claim_schemas <folder>,
#   origin_of <folder>
BOT_NAME="stonekey-bot"
BOT_EMAIL="stonekey-bot@stonekey.local"

# Whose images we trust: signed by this repository's own build workflow, on main. The only place that says so. The renderer,
# deliver.sh and the policy image-build (through publish-platform.sh) all use it.
PLATFORM_REPO="$(yq '.repository // ""' "$(dirname "${BASH_SOURCE[0]}")/../inventory/platform.yaml")"
[[ "$PLATFORM_REPO" =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ ]] || { echo "error: platform/inventory/platform.yaml: repository '$PLATFORM_REPO' must be <owner>/<name>" >&2; exit 1; }
# What runs on the clusters, written by the bot (docs/platform/github-delivery.md).
# shellcheck disable=SC2034 # for the scripts that source this
DEPLOY_REPO="$PLATFORM_REPO-deploy"
# shellcheck disable=SC2034
BUILD_ISSUER="https://token.actions.githubusercontent.com" BUILD_WORKFLOW="https://github.com/$PLATFORM_REPO/.github/workflows/build.yml@refs/heads/main"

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

# <org>/<repo> of the checkout a folder is in, or nothing.
origin_of() { git -C "$1" remote get-url origin 2>/dev/null | sed -nE 's#(\.git)?/?$##; s#^.*[:/]([^/:]+/[^/]+)$#\1#p' || true; }

# The LOCK file that covers a path in the GitOps repo, if any (docs/platform/locks.md).
lock_over() { # <gitops dir> <path inside it>
  local d="$2"
  while [ "$d" != . ]; do
    d="$(dirname "$d")"
    if [ -f "$1/$d/LOCK" ]; then echo "$d/LOCK" | sed 's/^\.\///'; return; fi
  done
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
