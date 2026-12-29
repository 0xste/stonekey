#!/usr/bin/env bash
# Makes a local cluster's API server clean up memory sooner. Each grew to 1.2 GB or more, out of the 10 GB a laptop has for
# everything. KIND's kubeadm version can't set this when the cluster is made. Safe to run again.
# Usage: api-memory.sh <cluster>
set -euo pipefail
node="${1:?usage: api-memory.sh <cluster>}-control-plane"; RUNTIME="${KIND_EXPERIMENTAL_PROVIDER:-docker}"
on() { "$RUNTIME" exec "$node" "$@"; }
manifest=/etc/kubernetes/manifests/kube-apiserver.yaml
! on grep -q GOGC "$manifest" || exit 0
# Made elsewhere and moved, because the node starts whatever it finds in that folder.
on sh -ec "sed 's|^    image: registry.k8s.io/kube-apiserver|    env: [{ name: GOGC, value: \"50\" }]\n&|' $manifest >/root/api.yaml; grep -q GOGC /root/api.yaml; mv /root/api.yaml $manifest"
ready() { on sh -c 'tr "\0" "\n" <"/proc/$(pgrep -o kube-apiserver)/environ" | grep -q GOGC' 2>/dev/null && on kubectl --kubeconfig /etc/kubernetes/admin.conf get --raw /readyz >/dev/null 2>&1; }
for _ in $(seq 60); do ! ready || exit 0; sleep 2; done
echo "error: the API server of $1 didn't come back" >&2; exit 1
