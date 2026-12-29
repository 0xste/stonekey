#!/usr/bin/env bash
# Deliver a service to deploy/ in this repo, everywhere but production (docs/platform/tenant-delivery.md).
# Two steps, so the one that reads tenant input has no write credential (.github/workflows/deliver.yml):
#
#   deliver.sh render <service-dir> <patch>   check it, render it, and save the change to deploy/ as a patch
#   deliver.sh copy <patch>                   refuse anything but the tenant's own files, then push to main
#
# <patch> is an absolute path. Next to it, <patch>.held says what a LOCK held back.
# Env: REPOSITORY (<org>/<repo>) and REPOSITORY_ID of the tenant; copy also needs SOURCE_SHA.
set -euo pipefail

infra="$(cd "$(dirname "$0")/../.." && pwd)"
die() { echo "error: $*" >&2; exit 1; }

# Built from this tenant's repository, by our build workflow on main, on GitHub's own machines. Says why not.
# One signature has to prove all of it, so each is checked by itself and its machine read from its own certificate:
# a tenant can run our workflow on a machine it controls, and Cosign has no option for that.
signed() { # <image>
  local tmp bundle
  [[ "$1" =~ ^[^@]+@sha256:[a-f0-9]{64}$ ]] || { echo "has no digest"; return 1; }
  tmp="$(mktemp -d)"
  cosign download signature "$1" >"$tmp/all" 2>"$tmp/err" || { echo "has no signature we can read ($(tail -1 "$tmp/err"))"; rm -r "$tmp"; return 1; }
  while IFS= read -r bundle; do
    printf '%s\n' "$bundle" >"$tmp/one"
    cosign verify-blob-attestation --bundle "$tmp/one" --type https://sigstore.dev/cosign/sign/v1 \
      --digest "${1##*:}" --digestAlg sha256 --certificate-oidc-issuer https://token.actions.githubusercontent.com \
      --certificate-identity https://github.com/0xste/stonekey/.github/workflows/build.yml@refs/heads/main \
      --certificate-github-workflow-repository "$REPOSITORY" >/dev/null 2>&1 || continue
    yq -p json -oy '.verificationMaterial.certificate.rawBytes' "$tmp/one" | base64 -d | openssl x509 -inform DER -noout -text |
      grep -A1 -F '1.3.6.1.4.1.57264.1.11:' | grep -c '[^-a-z]github-hosted$' >/dev/null || continue
    rm -r "$tmp"; return 0
  done <"$tmp/all"
  rm -r "$tmp"; echo "is not signed by the platform's build of $REPOSITORY"; return 1
}

render() { # <service-dir> <patch>
  "$infra/platform/render/validate.sh" "$1"
  # Real providers with a cluster outside production.
  PROVIDERS="$(yq '[.clusters[] | select(.provider != "kind" and (.env // "production") != "production") | .provider]
    | unique | join(" ")' "$infra/platform/inventory/clusters.yaml")"
  [ -n "$PROVIDERS" ] || die "the inventory has no real cluster outside production"
  local r=0; rm -f "$2.held"
  PROVIDERS="$PROVIDERS" GITOPS_MODE=monorepo GITOPS_DIR="$infra/deploy" REPO_DIR="${REPO_DIR:-$infra}" "$infra/platform/render/stonekey-render.sh" "$1" 2>"$2.log" || r=$?
  cat "$2.log" >&2
  # What a LOCK held is reported at the end, by copy, after the rest is deployed.
  case $r in 0) ;; 3) grep " held: locked at " "$2.log" | grep -v '^production ' >"$2.held" || rm "$2.held" ;; *) exit "$r" ;; esac
  git -C "$infra" add -A -- deploy ':(exclude,glob)deploy/clusters/*/production/**' \
    ':(exclude,glob)deploy/clusters/*/_hub/tenants/*/*/production/**'
  git -C "$infra" diff --cached --binary --no-renames >"$2"
  # Only reported here. Production will refuse them.
  local image why
  for image in $(cd "$infra" && for f in $(git diff --cached --name-only --diff-filter=d -- '*/workload.yaml'); do
      yq -N '.. | select(tag == "!!map" and has("image")) | .image | select(tag == "!!str")' "$f"; done | sort -u); do
    why="$(signed "$image")" || echo "warning: $image $why" >&2
  done
}

# Every staged change must be a regular file the renderer writes for this tenant, outside production.
check_paths() {
  local ns="${repository/\//--}" n='[a-z0-9-]+' tab=$'\t' own changes bad
  own="deploy/clusters/$n/(_hub/tenants/$ns/(_tenant|$n/_owners|$n/$n/$n)\.yaml|$n/$n/$n/(_cluster/tenants/$ns/(_tenant|$n)\.yaml|$repository/$n/(workload\.yaml|RENDER_INFO|claims/[^/]+\.yaml)))"
  changes="$(git diff --cached --raw --no-renames)"
  bad="$(grep -Ev "^:[0-7]+ (100644|000000) [^$tab]+$tab$own\$" <<<"$changes" || true
    grep -E "${tab}deploy/clusters/[^/]+/(_hub/tenants/[^/]+/[^/]+/)?production/" <<<"$changes" || true)"
  [ -z "$bad" ] || die "not allowed for $repository: $bad"
  # The renderer leaves out what is locked. This catches a lock added since then.
  local path lock
  while read -r path; do
    lock="$(lock_over "$infra/deploy" "${path#deploy/}")"
    [ -z "$lock" ] || die "locked since the render, at $lock ($(cat "deploy/$lock")); run the delivery again"
  done < <(git diff --cached --name-only --no-renames)
}

# A deploy that a LOCK held back in part is a failed run, once the rest is deployed.
finish() { # <patch> <message>
  echo "$2"; [ ! -s "$1.held" ] || { cat "$1.held" >&2; exit 1; }; exit 0
}

copy() { # <patch>
  [ -s "$1" ] || finish "$1" "nothing changed"
  # shortcut: a renamed repository is refused here, look the first name up by ID when tenants are other repositories.
  repository="$(tr '[:upper:]' '[:lower:]' <<<"$REPOSITORY")"
  # shellcheck source=../../local/scripts/gitops-init.sh
  . "$infra/local/scripts/gitops-init.sh"   # BOT_NAME, BOT_EMAIL
  cd "$infra"
  # main can move before the push: start again from the new main, never force.
  for _ in 1 2 3 4 5; do
    git fetch -q origin main
    git checkout -q --detach FETCH_HEAD
    git apply --index --whitespace=nowarn "$1" || die "deploy/ changed since the render; run the delivery again"
    check_paths
    git -c user.name="$BOT_NAME" -c user.email="$BOT_EMAIL" commit -q -m "chore: deploy $repository" \
      -m "Source: $repository@$SOURCE_SHA
Checks: passed${RUN_URL:+ ($RUN_URL)}"
    if git push -q origin HEAD:refs/heads/main; then finish "$1" "deployed $repository@$SOURCE_SHA"; fi
  done
  die "could not push to main"
}

case "${1:-}" in
  render) render "${2:?service folder}" "${3:?patch file}" ;;
  copy) copy "${2:?patch file}" ;;
  *) die "usage: $0 render <service-dir> <patch> | copy <patch>" ;;
esac
