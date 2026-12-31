#!/usr/bin/env bash
# Every part of `make test-all` has a CI job that runs it.
set -euo pipefail
targets="$(sed -n 's/^test-all: \(.*\) ##.*/\1/p' Makefile)"
[ -n "$targets" ] || { echo "no test-all in the Makefile"; exit 1; }
for t in $targets; do
  grep -qE "targets: .*$t([ \"]|$)" .github/workflows/ci.yml || { echo "no CI job runs $t"; exit 1; }
done
