# Some tests work on a copy of this repository without its tags, which can't build the CLI. So it is built once, here.
setup_suite() {
  local root; root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
  [ -z "${STONEKEY_CLI:-}" ] || return 0
  "$root/platform/render/stonekey-render.sh" --help >/dev/null
  STONEKEY_CLI="$root/build/cli/stonekey-$(<"$root/platform/render/cli-version")"; export STONEKEY_CLI
}
