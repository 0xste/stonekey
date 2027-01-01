#!/usr/bin/env bash
# Puts the platform's own layer in the GitOps repo, and commits it as stonekey-bot. Settings: publish-platform.sh --help
exec "$(dirname "${BASH_SOURCE[0]}")/stonekey.sh" publish "$@"
