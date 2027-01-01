#!/usr/bin/env bash
# Renders a service, with the CLI's `stonekey render` (cli/README.md). What it writes, its settings and exit codes: `stonekey-render.sh --help`.
#
#   stonekey-render.sh <repo>/.stonekey/<service>
#
# The file cli-version says which version of the CLI. It is built from its tag, once, and kept in build/cli/.
# STONEKEY_CLI is a program to use instead, such as one that isn't released yet.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

build() { # <version> <program>
  local tag="cli/$1" work
  # Without the tag, as on GitHub, only that one is fetched.
  git -C "$root" rev-parse -q --verify "refs/tags/$tag" >/dev/null || git -C "$root" fetch -q --depth 1 origin "refs/tags/$tag:refs/tags/$tag" \
    || { echo "error: no tag $tag, which platform/render/cli-version asks for" >&2; return 1; }
  mkdir -p "$(dirname "$2")"; work="$(mktemp -d "$2.XXXXXX")"
  # A name of its own first, because several renders may start at once.
  git -C "$root" archive "$tag" cli | tar -x -C "$work" \
    && (cd "$work/cli" && go build -trimpath -ldflags "-X stonekey.xyz/cli/internal/cmd.Version=$1" -o "$work/stonekey" .) >&2 \
    && mv "$work/stonekey" "$2" || { rm -rf "$work"; echo "error: can't build the CLI $1. It needs Go (.mise.toml)" >&2; return 1; }
  rm -rf "$work"
}

cli="${STONEKEY_CLI:-}"
if [ -z "$cli" ]; then
  version="$(<"$root/platform/render/cli-version")"
  [[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "error: platform/render/cli-version: '$version' must be like v0.1.0" >&2; exit 1; }
  cli="$root/build/cli/stonekey-$version"
  [ -x "$cli" ] || build "$version" "$cli"
fi
exec "$cli" --root "$root" render "$@"
