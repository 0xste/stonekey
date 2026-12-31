#!/usr/bin/env bats
# local/edge/edge-config.py: which machines the edge sends traffic to.

@test "the edge uses the machines that run, whatever they are called" {
  cd "$BATS_TEST_DIRNAME/../.."; t="$BATS_TEST_TMPDIR"
  yq -o=json platform/inventory/clusters.yaml >"$t/c"; yq -o=json platform/inventory/regions.yaml >"$t/r"
  printf '%s\n' "local-acceptance-1 local-acceptance-1-x7k2" "local-acceptance-1 local-acceptance-1-tenant-9fq" >"$t/nodes"
  python3 local/edge/edge-config.py "$t/c" "$t/r" 2 "$t/nodes" >"$t/envoy"
  machines() { C="$1" yq -p json -r '[.static_resources.clusters[] | select(.name == strenv(C)) | .load_assignment.endpoints[].lb_endpoints[].endpoint.address.socket_address.address] | join(" ")' "$t/envoy"; }
  [ "$(machines acceptance-eu-central)" = "local-acceptance-1-x7k2 local-acceptance-1-tenant-9fq" ]
  # Not running, so the names kind would give.
  [ "$(machines development-eu-west)" = "local-dev-1-control-plane local-dev-1-worker local-dev-1-worker2" ]
}
