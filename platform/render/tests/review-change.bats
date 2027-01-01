#!/usr/bin/env bats
# What a change does to a service, and its risk (platform/render/review-change.sh, docs/platform/change-review.md).

setup_file() {
  export REPOSITORY=example-org/example-service
  export INFRA="$BATS_TEST_DIRNAME/../../.."
  GITOPS_MODE=monorepo GITOPS_DIR="$BATS_FILE_TMPDIR/old" "$INFRA/platform/render/stonekey-render.sh" "$INFRA/tenant/example-service/.stonekey/example-api" >/dev/null 2>&1
}

setup() {
  old="$BATS_FILE_TMPDIR/old"; new="$BATS_TEST_TMPDIR/new"; cp -R "$old" "$new"
  prod="$new/clusters/eks/production/us-east/eks-prod-use1/example-org/example-service/example-api"
  [ -f "$prod/workload.yaml" ]
}

deployment() { yq -i "select(.kind == \"Deployment\") |= ($1)" "$prod/workload.yaml"; } # <yq expression>
review() { run "$INFRA/platform/render/review-change.py" "$old" "$new"; [ "$status" -eq 0 ]; }
row() { grep '^| Production |' <<<"$output"; }
is() { # <risk> <text in its row>
  review
  [[ "$(row)" == *"$2"*"| $1 |" ]] || { echo "$output"; false; }
}
high() { is '**High**' "$1"; [[ "$output" == *"look before you merge"* ]] || false; }
low() { is Low "$1"; [[ "$output" == *"safe to merge"* ]] || false; }

@test "no change says so" {
  review
  [ "$output" = "**Stonekey: nothing changes** ✅" ]
}

@test "low: more copies, more memory, another image or variable" {
  deployment '.spec.replicas = 4'; low 'copies: `3` → `4`'
  deployment '.spec.template.spec.containers[0].resources.limits.memory = "1Gi"'; low 'memory limit: `256Mi` → `1Gi`'
  deployment '.spec.template.spec.containers[0].image = "example/other@sha256:1"'; low 'image: '
  deployment '.spec.template.spec.containers[0].env += [{"name": "NEW", "value": "1"}]'; low 'variable NEW: nothing → `1`'
  [[ "$(row)" == *"pods restart, a new one before each old one goes"* ]] || false
}

@test "high: a single copy, or far fewer" {
  deployment '.spec.replicas = 1'; high 'copies: `3` → `1`'
  deployment '.spec.replicas = 0'; high 'copies: `3` → `0`'
}

@test "high: less memory, or a limit that goes" {
  deployment '.spec.template.spec.containers[0].resources.limits.memory = "128Mi"'; high 'memory limit: `256Mi` → `128Mi`'
  deployment 'del(.spec.template.spec.containers[0].resources.limits.memory)'; high 'memory limit: `256Mi` → nothing'
}

@test "high: what no rule knows, with its values in the details" {
  deployment '.spec.template.spec.hostNetwork = true'; high 'Deployment: `hostNetwork` changes'
  [[ "$output" == *"hostNetwork: None -> True"* ]] || false
}

@test "high: a label on a namespace, as it can be its security level" {
  f="$new/clusters/eks/production/us-east/eks-prod-use1/_cluster/tenants/example-org--example-service/namespace.yaml"
  [ -f "$f" ] || f="$(grep -rl 'kind: Namespace' "$new/clusters/eks/production/us-east/eks-prod-use1/_cluster" | head -1)"
  yq -i 'select(.kind == "Namespace").metadata.labels["pod-security.kubernetes.io/enforce"] = "privileged"' "$f"
  high 'pod-security.kubernetes.io/enforce` changes'
}

@test "a stored bucket that goes says what happens to its files, a claim that goes does not" {
  rm "$new"/clusters/eks/production/us-east/_buckets/*.yaml
  high 'StoredBucket `assets` is removed, **but only if it is empty**'
  cp "$old"/clusters/eks/production/us-east/_buckets/*.yaml "$new/clusters/eks/production/us-east/_buckets/"
  rm -r "$prod/claims"
  high 'Bucket `assets` is removed'
  [[ "$output" != *"only if it is empty"* ]] || false
}

@test "the same change on many clusters is one row, and always the same text" {
  # shellcheck disable=SC2044 # paths we made, without spaces
  for f in $(find "$new/clusters" -path '*/production/*' -name workload.yaml); do
    yq -i 'select(.kind == "Deployment") |= (.spec.replicas = 4 | .spec.template.spec.hostNetwork = true)' "$f"
  done
  review; first="$output"
  [ "$(row | wc -l | xargs)" = 1 ]; [[ "$(row)" == *"eks-prod-use1"*"gke-prod-euc1"* || "$(row)" == *"gke-prod-euc1"*"eks-prod-use1"* ]] || false
  review; [ "$output" = "$first" ]
}

@test "the command compares with a Git ref, and says what is refused" {
  repo="$BATS_TEST_TMPDIR/repo"; mkdir "$repo"
  (cd "$INFRA" && git ls-files -z platform claims charts tenant local/scripts Makefile .gitleaks.toml | tar --null -T - -cf -) | tar -xf - -C "$repo"
  cp "$INFRA"/platform/render/review-change.* "$repo/platform/render/"
  # On an older chart, which is a tag.
  yq -i '.chart.version = "0.1"' "$repo/tenant/example-service/.stonekey/example-api/values.yaml"
  git -C "$repo" init -q; git -C "$repo" add -A; git -C "$repo" -c user.name=t -c user.email=t@example.com commit -qm base; git -C "$repo" -c tag.gpgsign=false tag workload-v0.1.0
  values="$repo/tenant/example-service/.stonekey/example-api/production/values.yaml"
  yq -i '.replicaCount = 5' "$values"
  run "$repo/platform/render/review-change.sh" "$repo/tenant/example-service/.stonekey/example-api" HEAD
  [ "$status" -eq 0 ]; [[ "$output" == *'copies: `3` → `5`'* ]] || { echo "$output"; false; }
  yq -i '.replicaCount = "many"' "$values"
  run "$repo/platform/render/review-change.sh" "$repo/tenant/example-service/.stonekey/example-api" HEAD
  [ "$status" -eq 1 ]; [[ "$output" == *"Stonekey: refused"*"replicaCount"* ]] || { echo "$output"; false; }

  # An API that both versions lack is refused, one that only the next lacks is a warning, though nothing of it changed.
  git -C "$repo" checkout -q .
  yq -i 'del(.chart)' "$repo/tenant/example-service/.stonekey/example-api/values.yaml"
  chart="$repo/charts/workload/templates/old.yaml"
  printf 'apiVersion: flowcontrol.apiserver.k8s.io/v1beta3\nkind: FlowSchema\nmetadata: { name: old, namespace: {{ .Release.Namespace }} }\n' >"$chart"
  git -C "$repo" add -A; git -C "$repo" -c user.name=t -c user.email=t@example.com commit -qm old
  run "$repo/platform/render/review-change.sh" "$repo/tenant/example-service/.stonekey/example-api" HEAD
  [ "$status" -eq 1 ]; [[ "$output" == *"Not valid on Kubernetes 1.35.8, which runs now"*"FlowSchema"* ]] || { echo "$output"; false; }
  # It went in 1.32.
  sed -i.bak 's/:-1.35.8 1.36.8}/:-1.31.0 1.32.0}/' "$repo/platform/render/check-schemas.sh"
  yq -i 'del(.clusters[].kubernetes)' "$repo/platform/inventory/clusters.yaml"
  run "$repo/platform/render/review-change.sh" "$repo/tenant/example-service/.stonekey/example-api" HEAD
  [ "$status" -eq 0 ]; [[ "$output" == *"⚠️"*"Works now, but not on Kubernetes 1.32.0"*"FlowSchema"* ]] || { echo "$output"; false; }
}
