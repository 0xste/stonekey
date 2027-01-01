#!/usr/bin/env bash
# Checks a service without deploying it, as the platform does before anything reaches the GitOps repo (docs/platform/tenant-delivery.md):
#   validate.sh <repo>/.stonekey/<service>
exec "$(dirname "${BASH_SOURCE[0]}")/stonekey.sh" check "$@"
