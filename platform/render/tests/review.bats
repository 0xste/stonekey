#!/usr/bin/env bats
# What a change does to the real example service (docs/platform/change-review.md). What is risky is tested in cli/internal/review.

setup() {
  export REPOSITORY=example-org/example-service
  INFRA="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
}

@test "the command compares with a Git ref, and says what is refused" {
  repo="$BATS_TEST_TMPDIR/repo"; mkdir "$repo"
  (cd "$INFRA" && git ls-files -z platform claims charts tenant local/scripts Makefile .gitleaks.toml | tar --null -T - -cf -) | tar -xf - -C "$repo"
  # On an older chart, which is a tag.
  yq -i '.chart.version = "0.1"' "$repo/tenant/example-service/.stonekey/example-api/values.yaml"
  git -C "$repo" init -q; git -C "$repo" add -A; git -C "$repo" -c user.name=t -c user.email=t@example.com commit -qm base; git -C "$repo" -c tag.gpgsign=false tag workload-v0.1.0
  values="$repo/tenant/example-service/.stonekey/example-api/production/values.yaml"
  yq -i '.replicaCount = 5' "$values"
  run "$repo/platform/render/stonekey.sh" review "$repo/tenant/example-service/.stonekey/example-api" HEAD
  [ "$status" -eq 0 ]; [[ "$output" == *'copies: `3` → `5`'* ]] || { echo "$output"; false; }
  yq -i '.replicaCount = "many"' "$values"
  run "$repo/platform/render/stonekey.sh" review "$repo/tenant/example-service/.stonekey/example-api" HEAD
  [ "$status" -eq 1 ]; [[ "$output" == *"Stonekey: refused"*"replicaCount"* ]] || { echo "$output"; false; }

  # An API that both versions lack is refused, one that only the next lacks is a warning, though nothing of it changed.
  git -C "$repo" checkout -q .
  yq -i 'del(.chart)' "$repo/tenant/example-service/.stonekey/example-api/values.yaml"
  chart="$repo/charts/workload/templates/old.yaml"
  printf 'apiVersion: flowcontrol.apiserver.k8s.io/v1beta3\nkind: FlowSchema\nmetadata: { name: old, namespace: {{ .Release.Namespace }} }\n' >"$chart"
  git -C "$repo" add -A; git -C "$repo" -c user.name=t -c user.email=t@example.com commit -qm old
  run "$repo/platform/render/stonekey.sh" review "$repo/tenant/example-service/.stonekey/example-api" HEAD
  [ "$status" -eq 1 ]; [[ "$output" == *"Not valid on Kubernetes 1.35.8, which runs now"*"FlowSchema"* ]] || { echo "$output"; false; }
  # It went in 1.32.
  yq -i '.kubernetes = "1.31.0" | .nextKubernetes = "1.32.0"' "$repo/platform/inventory/platform.yaml"
  yq -i 'del(.clusters[].kubernetes)' "$repo/platform/inventory/clusters.yaml"
  run "$repo/platform/render/stonekey.sh" review "$repo/tenant/example-service/.stonekey/example-api" HEAD
  [ "$status" -eq 0 ]; [[ "$output" == *"⚠️"*"Works now, but not on Kubernetes 1.32.0"*"FlowSchema"* ]] || { echo "$output"; false; }
}
