# shellcheck shell=bash
# What more than one platform script needs. Sourced, never run:
#   commit_as_bot <repo> <message>, lock_over <gitops dir> <path>, bucket_id <provider> <env> <region> <namespace> <claim>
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
