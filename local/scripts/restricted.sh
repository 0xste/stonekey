# shellcheck shell=bash
# For scripts that start a pod on the hub, where every namespace refuses root (platform/hub/policies/namespaces.yaml):
#   kubectl run "$pod" --override-type=strategic --overrides="$(restricted "$pod")" ...
restricted() { # <pod>
  echo '{"spec":{"securityContext":{"runAsNonRoot":true,"runAsUser":1000,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"'"$1"'","securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}}}]}}'
}
