#!/usr/bin/env bash
# Lets this machine's kubectl reach a local cluster, as the context kind-<cluster>. Run again after its control plane was replaced.
# Usage: kubeconfig.sh <cluster> [file, if not your own kubeconfig]
set -euo pipefail
cluster="${1:?usage: kubeconfig.sh <cluster> [file]}"; RUNTIME="${KIND_EXPERIMENTAL_PROVIDER:-docker}"
file=(); [ -z "${2:-}" ] || file=(--kubeconfig "$2")
kind export kubeconfig --name "$cluster" ${file[@]+"${file[@]}"} 2>/dev/null
# KIND would go through the load balancer, which only answers other containers (cli/internal/publish/templates/class.yaml.tmpl). The machine itself answers here.
if $RUNTIME container inspect "$cluster-lb" >/dev/null 2>&1; then
  node="$($RUNTIME ps --filter "label=io.x-k8s.kind.cluster=$cluster" --filter label=io.x-k8s.kind.role=control-plane --format '{{.Names}}' | head -1)"
  kubectl config ${file[@]+"${file[@]}"} set-cluster "kind-$cluster" --server="https://$($RUNTIME port "$node" 6443/tcp | head -1)" >/dev/null
fi
