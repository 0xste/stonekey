#!/usr/bin/env bash
# No secrets in any tracked file. The gitleaks hook only reads what is about to be committed, which in CI is nothing.
# Scans a copy of the index, so generated files on a laptop (build/, .local/) don't count.
set -euo pipefail
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
git checkout-index -a --prefix="$tmp/"
gitleaks dir "$tmp" --redact --no-banner
