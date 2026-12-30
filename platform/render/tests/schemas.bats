#!/usr/bin/env bats
# platform/render/check-schemas.sh. Needs the schemas, which it downloads once.

setup() { D="$BATS_TEST_TMPDIR/in"; mkdir "$D"; }
check() { run "$BATS_TEST_DIRNAME/../check-schemas.sh" "$D"; echo "$output"; }

@test "schemas: a removed Kubernetes API fails, a custom kind is skipped" {
  printf 'apiVersion: argoproj.io/v1alpha1\nkind: Application\nmetadata: { name: a }\n---\napiVersion: gateway.networking.k8s.io/v1\nkind: Gateway\nmetadata: { name: a }\n---\napiVersion: externaldns.k8s.io/v1alpha1\nkind: DNSEndpoint\nmetadata: { name: a }\n' >"$D/custom.yaml"
  check; [ "$status" -eq 0 ]
  printf 'apiVersion: flowcontrol.apiserver.k8s.io/v1beta3\nkind: FlowSchema\nmetadata: { name: a }\n' >"$D/removed.yaml"
  check; [ "$status" -ne 0 ]; [[ "$output" == *"could not find schema for FlowSchema"* ]] || false
}

@test "schemas: the next version is checked too, and named" {
  printf 'apiVersion: v1\nkind: Namespace\nmetadata: { name: a }\nspec: { nonsense: true }\n' >"$D/wrong.yaml"
  KUBE_VERSIONS=1.36.8 check; [ "$status" -ne 0 ]; [[ "$output" == *"not valid on Kubernetes 1.36.8"* ]] || false
}

@test "schemas: nothing to check is an error" { check; [ "$status" -ne 0 ]; }
