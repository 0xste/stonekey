#!/usr/bin/env bash
# Make build/gitops/ a git repo that only the platform scripts commit to, and install the
# post-commit hook that triggers Argo CD. Idempotent.
#
#   gitops-init.sh
set -euo pipefail
infra="$(cd "$(dirname "$0")/../.." && pwd)"
GITOPS_DIR="${GITOPS_DIR:-$infra/build/gitops}"
# shellcheck source=../../platform/render/shared.sh
. "$infra/platform/render/shared.sh"

init() {
  mkdir -p "$GITOPS_DIR"
  if [ ! -d "$GITOPS_DIR/.git" ]; then
    git -C "$GITOPS_DIR" init -q -b main
    cat >"$GITOPS_DIR/README.md" <<'EOF'
# gitops (local)

The repo the local clusters reconcile from. **Don't edit or commit by hand,** except a `LOCK`
(`stonekey/docs/platform/locks.md`). Only the platform scripts write here, the same way only the render bot writes to deploy/ in the monorepo:

- `stonekey/platform/render/stonekey-render.sh` (called by each tenant's `scripts/render.sh`) writes
  `clusters/<provider>/<env>/<region>/<cluster>/<org>/<repo>/<service>/` and the tenancy files in
  `clusters/.../<cluster>/_cluster/tenants/`
- `stonekey/platform/render/publish-platform.sh` assembles `platform/` (hub: `platform/hub` = stonekey platform/hub + claims + local/emulators + one EnvironmentConfig per workload cluster in `platform/hub/environments/`; every workload cluster: `platform/workload`)

Every commit is reconciled by Argo CD on the running local clusters straight away.
EOF
    commit_as_bot "$GITOPS_DIR" "init gitops repo"
  fi
  install -m 0755 "$infra/local/scripts/hooks/post-commit" "$GITOPS_DIR/.git/hooks/post-commit"
  # Guard against hand commits: anything not authored by the bot is refused, except a LOCK.
  cat >"$GITOPS_DIR/.git/hooks/pre-commit" <<EOF
#!/usr/bin/env bash
[ "\$(git var GIT_AUTHOR_IDENT | sed 's/ <.*//')" = "$BOT_NAME" ] && exit 0
git diff --cached --name-only --no-renames | grep -qvE '(^|/)LOCK\$' || exit 0
echo "gitops: hand commits are not allowed; re-render with the tenant's scripts/render.sh or make publish-platform" >&2
exit 1
EOF
  chmod 0755 "$GITOPS_DIR/.git/hooks/pre-commit"
  echo "gitops: $GITOPS_DIR ready (branch main, $(git -C "$GITOPS_DIR" rev-parse --short HEAD))"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then init; fi
