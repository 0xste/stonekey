#!/usr/bin/env bash
# Renders a service into the GitOps repo: stonekey-render.sh <repo>/.stonekey/<service>. Settings and exit codes: stonekey-render.sh --help
exec "$(dirname "${BASH_SOURCE[0]}")/stonekey.sh" render "$@"
