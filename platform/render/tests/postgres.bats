#!/usr/bin/env bats
# What CloudNativePG may do, and where it runs (docs/platform/postgres.md#hardening-cloudnativepg). Which namespaces it works in is tested with the
# compositions (platform/hub/crossplane/tests), and all of it on a cluster (local/scripts/e2e.sh).

setup() {
  cd "$BATS_TEST_DIRNAME/../../.." || return
  app=platform/hub/addons/postgres-operator.yaml ours=platform/workload/postgres/operator.yaml databases=platform/workload/postgres/databases.yaml
  values() { yq ".spec.template.spec.source.helm.valuesObject | $1" "$app"; }
}
# One line for each right of a role: <groups> <kinds> <names> <verbs>
rights() { K="$1" N="$2" yq -N 'select(.kind == strenv(K) and .metadata.name == strenv(N)) | .rules[] | [(.apiGroups | join(",") | sub("^$", "core")), (.resources | join(",")), (.resourceNames // ["-"] | join(",")), (.verbs | join(","))] | join(" ")' "$ours" | grep .; }
# <kind of binding> [namespace]: who has which role
bound() { K="$1" yq -N 'select(.kind == strenv(K)) | .roleRef.kind + "/" + .roleRef.name + " " + (.metadata.namespace // "everywhere") + " " + (.subjects[] | .namespace + "/" + .name)' "$ours" | sort; }
none() { [ -z "$1" ] || { printf 'FOUND\n%s\n' "$1"; return 1; }; }

@test "postgres operator: on the whole cluster it only looks at nodes, and changes its own two admission checks" {
  [ "$(values .rbac.create)" = false ] # the chart's own rights
  [ "$(values .serviceAccount.name)" = cnpg-manager ]
  [ "$(bound ClusterRoleBinding)" = "ClusterRole/postgres-operator everywhere cnpg-system/cnpg-manager" ]
  [ "$(bound RoleBinding)" = "$(printf '%s\n' "Role/postgres-operator cnpg-system cnpg-system/cnpg-manager" "Role/stonekey-crossplane cnpg-system crossplane-system/crossplane")" ]
  diff <(rights ClusterRole postgres-operator) - <<'LIST'
core nodes - get,list,watch
postgresql.cnpg.io clusterimagecatalogs - get,list,watch
admissionregistration.k8s.io mutatingwebhookconfigurations cnpg-mutating-webhook-configuration get,patch
admissionregistration.k8s.io validatingwebhookconfigurations cnpg-validating-webhook-configuration get,patch
LIST
}

@test "postgres operator: it runs no commands in a pod, nowhere" {
  all="$(yq -N 'select(.kind == "*Role") | .rules[] | (.apiGroups + .resources + .verbs)[]' "$ours" | sort -u)"; [ -n "$all" ]
  none "$(grep -E '\*|^pods/(exec|attach|portforward|proxy|ephemeralcontainers)$|^nodes/|^serviceaccounts/|^(escalate|bind|impersonate)$' <<<"$all" || true)"
}

@test "postgres operator: Crossplane changes only its Deployment, and can't make or delete one" {
  [ "$(rights Role stonekey-crossplane)" = "apps deployments cnpg-controller-manager get,patch" ]
  [ "$(values .fullnameOverride)" = cnpg-controller-manager ]
  manifest="$(yq '.spec.pipeline[0].input.inline.template' platform/hub/crossplane/postgres/composition.yaml)"
  grep -qF 'metadata: { name: cnpg-controller-manager, namespace: cnpg-system }' <<<"$manifest"
}

@test "postgres operator: off at first, and never told to work everywhere" {
  [ "$(values .replicaCount)" = 0 ]
  # An empty list, or none, is every namespace. In the chart's own settings it is read too late.
  [ "$(values '.additionalEnv[] | select(.name == "WATCH_NAMESPACE") | .value')" = cnpg-system ]
  # False limits the admission checks to the operator's own namespace too, so nothing would check a database.
  [ "$(values '.config.clusterWide')" = null ]
  # Argo CD leaves these two to Crossplane, and nothing else.
  [ "$(yq '.spec.template.spec.ignoreDifferences[] | .name + " " + (.jqPathExpressions | join(" , "))' "$app")" = \
    'cnpg-controller-manager .spec.replicas , .spec.template.spec.containers[] | select(.name == "manager") | .env[] | select(.name == "WATCH_NAMESPACE") | .value' ]
  yq -e '.spec.template.spec.syncPolicy.syncOptions | contains(["RespectIgnoreDifferences=true"])' "$app"
}

@test "postgres operator: closed network, the strictest pods, on the platform's nodes" {
  [ "$(yq -N 'select(.kind == "Namespace") | .metadata.name + " " + .metadata.labels."pod-security.kubernetes.io/enforce"' "$ours")" = "cnpg-system restricted" ]
  diff <(yq -N -o json -I0 'select(.kind == "CiliumNetworkPolicy") | [.metadata.namespace, .spec.endpointSelector, (.spec.ingress[] | [(.fromEntities // .), (.toPorts[].ports[].port)]), (.spec.egress[] | [(.toEntities // .toEndpoints), ((.toPorts // [])[].ports[].port)])]' "$ours" | grep -vxF '[]') - <<'LIST'
["cnpg-system",{},[["kube-apiserver","remote-node","host"],"9443"],[["kube-apiserver"]],[[{"matchLabels":{"k8s:cnpg.io/podRole":"instance"},"matchExpressions":[{"key":"k8s:io.kubernetes.pod.namespace","operator":"Exists"}]}],"8000","5432"]]
LIST
  [ "$(values '.nodeSelector."stonekey.xyz/node-pool"')" = platform ]
  [ "$(values '.containerSecurityContext // .podSecurityContext // .hostNetwork')" = null ] # the chart's own are strict
}

@test "postgres operator: its image is CloudNativePG's own, of the chart's version, by digest" {
  [ "$(values .image.repository)" = null ]
  version="$(sed -n 's/.*targetRevision: .* # CloudNativePG //p' "$app")"; [ -n "$version" ]
  [[ "$(values .image.tag)" =~ ^"$version"@sha256:[0-9a-f]{64}$ ]] || false
}

@test "stored postgres: Crossplane only deletes a service's way in on a cluster, and can't bind other roles than the two" {
  ours="$databases"
  diff <(rights ClusterRole stonekey-crossplane-postgres) - <<'LIST'
core secrets - get,create,update,patch
cilium.io ciliumnetworkpolicies - get,create,update,patch,delete
postgresql.cnpg.io clusters,databaseroles - get,create,update,patch
LIST
  yq '.spec.pipeline[].input.inline.template' platform/hub/crossplane/registration/composition.yaml >"$BATS_TEST_TMPDIR/registration"
  diff <(grep -E 'resources: \[(namespaces|rolebindings|clusterroles)\]' "$BATS_TEST_TMPDIR/registration" | sed 's/^ *//') - <<'LIST'
- { apiGroups: [""], resources: [namespaces], verbs: [get, create, update, patch] }
- { apiGroups: [rbac.authorization.k8s.io], resources: [rolebindings], verbs: [get, create, update, patch] }
- { apiGroups: [rbac.authorization.k8s.io], resources: [clusterroles], resourceNames: [postgres-operator-databases, stonekey-crossplane-postgres], verbs: [bind] }
LIST
  # Its name on a cluster, as the registration gives it. With another one, the rule on namespaces and bindings is about nobody.
  yq -N 'select(.metadata.name == "crossplane-postgres") | .spec.matchConditions[].expression' "$databases" | grep -qF '"system:serviceaccount:crossplane-system:crossplane"'
}

@test "stored postgres: every policy on a cluster refuses, and refuses if it can't tell" {
  names="$(yq -N 'select(.kind == "ValidatingAdmissionPolicy") | .metadata.name + " " + .spec.failurePolicy' "$databases" | sort)"
  [ "$names" = "$(printf '%s\n' "crossplane-postgres Fail" "keep-databases Fail")" ]
  [ "$(yq -N 'select(.kind == "ValidatingAdmissionPolicyBinding") | .spec.policyName + " " + (.spec.validationActions | join(","))' "$databases" | sort | xargs)" = "crossplane-postgres Deny keep-databases Deny" ]
}

@test "local storage: only on clusters that a hub makes on this machine" {
  apps=platform/bootstrap/root-apps.yaml own=platform/hub/addons/local-storage.yaml
  [ "$(yq -N 'select(.metadata.name == "platform-workload") | .spec.template.spec.source | .path + " " + .directory.exclude' $apps)" = "platform/workload local-storage/*" ]
  [ "$(yq '.spec.template.spec.source.path' $own)" = platform/workload/local-storage ]
  [ "$(yq -o json -I0 '.spec.generators' $own)" = '[{"clusters":{"selector":{"matchLabels":{"stonekey.xyz/role":"workload","stonekey.xyz/provider":"kind"},"matchExpressions":[{"key":"crossplane.io/composite","operator":"Exists"}]}}}]' ]
  # Its images come with the node and have no digest, so one from elsewhere must never do.
  f=platform/workload/local-storage/local-path.yaml
  [ "$( (yq -N 'select(.kind == "Deployment") | .spec.template.spec.containers[].imagePullPolicy' $f; yq -N 'select(.kind == "ConfigMap") | .data."helperPod.yaml" | from_yaml | .spec.containers[].imagePullPolicy' $f) | xargs)" = "Never Never" ]
  none "$(yq -N 'select(.kind == "ClusterRole") | .rules[].resources[] | select(. == "pods*" or . == "secrets" or . == "configmaps")' $f)"
}
