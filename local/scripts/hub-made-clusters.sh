#!/usr/bin/env bash
# Stops if the hub made clusters. Only the hub knows their machines and keys, so a new hub would make them a second time.
# shortcut: goes once those are in the backup, docs/platform/clusters.md, step 4.
set -euo pipefail
GITOPS_DIR="${GITOPS_DIR:-$(cd "$(dirname "$0")/../.." && pwd)/build/gitops}"
made="$(find "$GITOPS_DIR/platform/clusters" -name '*.yaml' ! -name namespace.yaml ! -name class.yaml 2>/dev/null | sed 's#.*/##; s#\.yaml$##' | sort | xargs)"
[ -z "$made" ] || { echo "error: the hub made $made, and a new hub would make it again. First: make down CLUSTER=<each>" >&2; exit 1; }
