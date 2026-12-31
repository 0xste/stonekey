#!/usr/bin/env bash
# Recovery drill, local only: loses the hub, brings it back, and says how long that took and what was lost.
#   drill-hub.sh              say what it would do
#   CONFIRM=yes drill-hub.sh  do it. Deletes the hub cluster. Workload clusters stay
# Before: puts a value in OpenBao and a file in the example's bucket, and backs OpenBao up. While the hub is gone, asks
# the example service every second. After: the value, the file and the bucket have to be the same ones.
set -euo pipefail
infra="$(cd "$(dirname "$0")/../.." && pwd)"; cd "$infra"
. local/scripts/restricted.sh
inventory=platform/inventory/clusters.yaml; hub="$(yq '.clusters[] | select(.provider == "kind" and .role == "mgmt") | .cluster' "$inventory")"
cluster="${CLUSTER:-local-dev-1}"; ns=example-org--example-service; claim="$cluster--assets"
h() { kubectl --context "kind-$hub" "$@"; }; k() { kubectl --context "kind-$cluster" "$@"; }
running="$(kind get clusters 2>/dev/null)"
others=(); while read -r c; do ! grep -qx "$c" <<<"$running" || others+=("$c"); done < <(yq '.clusters[] | select(.provider == "kind" and .role != "mgmt") | .cluster' "$inventory")
local/scripts/hub-made-clusters.sh
if [ "${CONFIRM:-}" != yes ]; then
  echo "would delete the cluster $hub, make it again, restore OpenBao, and register ${others[*]:-nothing}. Run it with CONFIRM=yes"; exit 0
fi
{ grep -qx "$hub" <<<"$running" && grep -qx "$cluster" <<<"$running"; } || { echo "error: $hub and $cluster must both run" >&2; exit 1; }

T="$(mktemp -d)"; probe=""; trap '[ -z "$probe" ] || kill "$probe" 2>/dev/null || true; rm -rf "$T"' EXIT
bad=0; check() { if [ "$2" = "$3" ]; then echo "  ok    $1"; else echo "  FAIL  $1: '$2', not '$3'"; bad=1; fi; }
began=$SECONDS
step() { # <what> <command...>
  local what="$1" from=$SECONDS; shift
  "$@" </dev/null >"$T/log" 2>&1 || { echo "error: $what failed"; tail -20 "$T/log"; exit 1; }
  echo "  $((SECONDS - from))s  $what"
}
bao() { h -n openbao exec deploy/openbao -- env BAO_ADDR=http://127.0.0.1:8200 BAO_TOKEN=local-only bao "$@"; }
s3() { # through the hub's own address for it, as the provider does
  local pod="drill-$RANDOM"
  h -n aws-emulator run "$pod" --override-type=strategic --overrides="$(restricted "$pod")" --rm -i --quiet --restart=Never --image=docker.io/amazon/aws-cli:2.43.7 --env AWS_ACCESS_KEY_ID=drill --env AWS_SECRET_ACCESS_KEY=drill \
    --env AWS_DEFAULT_REGION=eu-west-1 --env AWS_ENDPOINT_URL=http://aws-emulator.aws-emulator.svc.cluster.local:4566 --command -- sh -c "$1"
}
bucket_name() { h -n "$ns" get buckets.platform.stonekey.xyz "$claim" -o jsonpath='{.status.bucketName}'; }
# Crossplane notes when it creates something, and not when it finds it. The bucket's own date is no use: S3 changes it with any setting.
made() { h -n stonekey-buckets get buckets.s3.aws.m.upbound.io "$bucket" -o json | yq -p json '.metadata.annotations | has("crossplane.io/external-create-succeeded")'; }

echo "== before"
value="drill-$RANDOM$RANDOM"; bucket="$(bucket_name)"; [ -n "$bucket" ] || { echo "error: the example has no bucket yet" >&2; exit 1; }
bao kv put secret/_hub/drill VALUE="$value" >/dev/null
s3 "echo $value | aws s3 cp - s3://$bucket/drill --no-progress" >/dev/null
job="drill-$RANDOM"; h -n openbao create job "$job" --from=cronjob/openbao-backup >/dev/null; h -n openbao wait "job/$job" --for=condition=Complete --timeout=180s >/dev/null
backup="$(h -n openbao logs "job/$job" -c upload | grep -oE '[^/ ]+\.snap$' | tail -1)"; [ -n "$backup" ] || { echo "error: no backup was made" >&2; exit 1; }
echo "  a value, a file, and the backup $backup"
host="$(k -n "$ns" get httproute example-api -o jsonpath='{.spec.hostnames[0]}')"
# Through the gateway, from the cluster's own node, so nothing of the hub is in the way.
visit() { "${KIND_EXPERIMENTAL_PROVIDER:-docker}" exec "$cluster-control-plane" curl -sf -o /dev/null -m 5 -H "Host: $host" http://localhost:30080/; }
visit || { echo "error: $host doesn't answer" >&2; exit 1; }
( while :; do if visit; then echo ok; else echo failed; fi >>"$T/requests"; sleep 1; done ) & probe=$!

echo "== the hub is lost"
lost=$SECONDS
step "deleted" kind delete cluster --name "$hub"
step "a new hub" make --no-print-directory up-hub
step "OpenBao restored" make --no-print-directory secrets-restore FROM="$backup"
for c in ${others[@]+"${others[@]}"}; do step "$c registered" make --no-print-directory register CLUSTER="$c"; done
for c in ${others[@]+"${others[@]}"}; do step "$c healthy" make --no-print-directory wait CLUSTER="$c"; done
echo "  $((SECONDS - lost))s  in all, from losing it"
kill "$probe" 2>/dev/null || true; wait "$probe" 2>/dev/null || true; probe=""

echo "== after"
check "the value entered before is there" "$(bao kv get -field=VALUE secret/_hub/drill 2>/dev/null)" "$value"
h -n "$ns" wait "buckets.platform.stonekey.xyz/$claim" --for=condition=Ready --timeout=300s >/dev/null || true
check "the bucket has the same name" "$(bucket_name)" "$bucket"
check "and was found, not made again" "$(made)" false
check "the file in it is there" "$(s3 "aws s3 cp s3://$bucket/drill -")" "$value"
check "requests the service missed, of $(grep -c . "$T/requests")" "$(grep -c failed "$T/requests" || true)" 0
bao kv metadata delete secret/_hub/drill >/dev/null; s3 "aws s3 rm s3://$bucket/drill" >/dev/null
echo "took $((SECONDS - began))s"; exit "$bad"
