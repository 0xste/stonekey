#!/usr/bin/env bash
# Geo routing end to end, through the global edge (needs the prod pair up, plus `make edge-up`).
#   1. regional hostnames reach only their own region
#   2. global hostname: strict by geography (x-client-geo), default region for unknown geographies
#   3. failover: stop every node of one region's cluster, and global traffic for its geography moves to the other
#      region while that region's own hostname fails; restart it, and traffic comes back
#
#   geo-e2e.sh [service] [namespace]    (default example-api example-org--example-service)
set -euo pipefail
infra="$(cd "$(dirname "$0")/../.." && pwd)"
RUNTIME="${KIND_EXPERIMENTAL_PROVIDER:-docker}"
svc="${1:-example-api}" ns="${2:-example-org--example-service}"
domain="$(yq '.environments.production.domain.kind' "$infra/platform/inventory/regions.yaml")"
US="$(yq '.clusters[] | select(.provider=="kind" and (.role // "workload")=="workload" and .env=="production" and .region=="us-east") | .cluster' "$infra/platform/inventory/clusters.yaml")"
# Every node of a KIND cluster carries this label (control plane and workers alike).
us_nodes() { $RUNTIME ps -a --filter "label=io.x-k8s.kind.cluster=$US" --format '{{.Names}}'; }
stop_us()  { for n in $(us_nodes); do $RUNTIME stop "$n" >/dev/null; done; }
start_us() { for n in $(us_nodes); do $RUNTIME start "$n" >/dev/null; done; }
fail=0
ok()  { echo "  ok    $*"; }
bad() { echo "  FAIL  $*"; fail=1; }

served_by() {  # served_by <host-label> [geo]  -> region from x-stonekey-region, or HTTP code on failure
  local h="$svc.$ns.$1.$domain" hdr=()
  [ -n "${2:-}" ] && hdr=(-H "x-client-geo: $2")
  local resp code
  resp="$(curl -s -o /dev/null -D - --max-time 5 ${hdr[@]+"${hdr[@]}"} --resolve "$h:8088:127.0.0.1" "http://$h:8088/" || true)"
  code="$(echo "$resp" | awk 'NR==1 {print $2}')"
  if [ "$code" = 200 ]; then echo "$resp" | awk -F': ' 'tolower($1)=="x-stonekey-region" {gsub("\r",""); print $2}'
  else echo "http-${code:-none}"; fi
}
expect() {  # expect <want> <desc> <served_by args...>
  local want="$1" desc="$2"; shift 2
  local got; got="$(served_by "$@")"
  [ "$got" = "$want" ] && ok "$desc -> $got" || bad "$desc -> $got (want $want)"
}
WAIT="${GEO_WAIT:-180}"  # a 3-node cluster restart (kubelet, gateway proxy) takes over a minute
eventually() {  # eventually <want> <desc> <served_by args...>  (up to $WAIT s)
  local want="$1" desc="$2" got="" t0; shift 2; t0=$(date +%s)
  while [ $(( $(date +%s) - t0 )) -lt "$WAIT" ]; do got="$(served_by "$@")"; [ "$got" = "$want" ] && break; sleep 2; done
  [ "$got" = "$want" ] && ok "$desc -> $got after $(( $(date +%s) - t0 ))s" || bad "$desc -> $got (want $want, ${WAIT}s)"
}

# Envoy treats every upstream as unhealthy until its first active health check passes, so a
# freshly started edge would send everything to the failover region. Wait for all hosts healthy.
edge_healthy() {  # admin reachable, every host checked at least once, none failing
  local c; c="$(curl -sf localhost:9901/clusters)" || return 1
  grep -q 'health_flags::' <<<"$c" || return 1
  ! grep -qE 'health_flags::.*(failed_active_hc|pending_active_hc|pending_dynamic_removal)' <<<"$c"
}
# A cluster that just restarted can flap, and Envoy spills a share of traffic to the failover
# priority while any host is down, so require 10s of continuous health, not a single sample.
t0=$(date +%s) streak=0
while [ "$streak" -lt 5 ]; do
  [ $(( $(date +%s) - t0 )) -lt "$WAIT" ] || { echo "edge upstreams not stably healthy after ${WAIT}s"; exit 1; }
  if edge_healthy; then streak=$((streak + 1)); else streak=0; fi
  sleep 2
done
echo "edge: every upstream healthy for 10s (after $(( $(date +%s) - t0 ))s)"

echo "== regional hostnames"
expect us-east    "us-east hostname"    us-east
expect eu-central "eu-central hostname" eu-central

echo "== global, strict by geography"
expect us-east    "global, client NA"      global NA
expect us-east    "global, client SA"      global SA
expect eu-central "global, client EU"      global EU
expect eu-central "global, client AF"      global AF
expect us-east    "global, client AS (default region)" global AS
expect us-east    "global, no geo header (default region)" global

echo "== failover: stop $US (us-east)"
[ -n "$(us_nodes)" ] || { echo "error: no nodes found for $US"; exit 1; }
stop_us
trap 'start_us 2>/dev/null || true' EXIT
eventually eu-central "global, client NA while us-east is down" global NA
expect eu-central "global, client EU unaffected" global EU
r="$(served_by us-east)"; [ "$r" != us-east ] && ok "us-east hostname fails while down ($r)" || bad "us-east hostname still served"

echo "== recovery: start $US"
start_us; trap - EXIT
eventually us-east "global, client NA after recovery" global NA

[ "$fail" = 0 ] && echo "PASS (geo)" || { echo "FAILED (geo)"; exit 1; }
