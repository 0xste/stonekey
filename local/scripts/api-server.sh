#!/usr/bin/env bash
# Settings for a local cluster's API server that KIND can't give it when the cluster is made. Safe to run again.
#   memory      clean up sooner: each grew to 1.2 GB or more, out of the 10 GB a laptop has for everything
#   audit log   who changed what directly, by local/kind/audit-policy.yaml, in /var/log/kubernetes on the node
# Usage: api-server.sh <cluster>
set -euo pipefail
node="${1:?usage: api-server.sh <cluster>}-control-plane"; RUNTIME="${KIND_EXPERIMENTAL_PROVIDER:-docker}"
policy="$(cd "$(dirname "$0")/.." && pwd)/kind/audit-policy.yaml"
on() { "$RUNTIME" exec -i "$node" "$@"; }
manifest=/etc/kubernetes/manifests/kube-apiserver.yaml
now="$(on cat "$manifest")"
# The policy's checksum is in there too, so a changed policy also restarts it.
new="$(SUM="$(shasum -a 256 "$policy" | cut -c1-16)" yq '
  .metadata.annotations."stonekey.xyz/audit-policy" = strenv(SUM) |
  .spec.containers[0] |= (
    .env = [{"name": "GOGC", "value": "50"}] |
    .command = [.command[] | select(test("^--audit-") | not)] + ["--audit-policy-file=/etc/kubernetes/audit/policy.yaml", "--audit-log-path=/var/log/kubernetes/audit.log", "--audit-log-maxsize=20", "--audit-log-maxbackup=2"] |
    .volumeMounts = [.volumeMounts[] | select(.name | test("^audit") | not)] + [{"name": "audit-policy", "mountPath": "/etc/kubernetes/audit", "readOnly": true}, {"name": "audit-log", "mountPath": "/var/log/kubernetes"}]) |
  .spec.volumes = [.spec.volumes[] | select(.name | test("^audit") | not)] + [{"name": "audit-policy", "hostPath": {"path": "/etc/kubernetes/audit", "type": "DirectoryOrCreate"}}, {"name": "audit-log", "hostPath": {"path": "/var/log/kubernetes", "type": "DirectoryOrCreate"}}]' <<<"$now")"
[ "$new" != "$now" ] || exit 0
on sh -c 'mkdir -p /etc/kubernetes/audit && cat >/etc/kubernetes/audit/policy.yaml' <"$policy"
old="$(on pgrep -o kube-apiserver || true)"
# Made elsewhere and moved, because the node starts whatever it finds in that folder.
on sh -c "cat >/root/api.yaml && mv /root/api.yaml $manifest" <<<"$new"
ready() { local pid; pid="$(on pgrep -o kube-apiserver)" && [ "$pid" != "$old" ] && on kubectl --kubeconfig /etc/kubernetes/admin.conf get --raw /readyz; }
for _ in $(seq 60); do ! ready >/dev/null 2>&1 || exit 0; sleep 2; done
echo "error: the API server of $1 didn't come back" >&2; exit 1
