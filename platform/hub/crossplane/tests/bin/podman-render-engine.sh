#!/usr/bin/env bash
# Stand-in for the Crossplane core binary, for `crossplane render --crossplane-binary=<this>`.
#
# The CLI normally runs `crossplane internal render` in the Crossplane image itself, attaching to
# the container's stdin through the Docker API before starting it. Podman's Docker-compatible API
# answers that attach with HTTP 500 ("unable to upgrade to tcp"), so on Podman we run the same
# pinned image with the podman CLI and pass stdin/stdout through. --network=host lets it reach
# the function containers, which publish their gRPC ports on the Podman host's loopback.
set -euo pipefail
exec podman run --rm -i --network=host "${CROSSPLANE_RENDER_IMAGE:?set by platform/hub/crossplane/tests/crossplane-check.sh}" "$@"
