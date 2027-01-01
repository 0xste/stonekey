#!/usr/bin/env bats
# platform/render/validate.sh with the real chart, inventory and example service.

setup() {
  INFRA="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
  SVC="$BATS_TEST_TMPDIR/.stonekey/example-api"; export REPOSITORY=example-org/example-service
  cp -R "$INFRA/tenant/example-service/.stonekey" "$BATS_TEST_TMPDIR/"
  base="$SVC/values.yaml"
  # Built at run time, so this file holds nothing that looks like a secret.
  secret="ghp_$(printf 'aB3dE5fG7hJ9kL1mN2pQ4rS6tU8vW0xY%s' 'z1C2')"
}

validate() { run "$INFRA/platform/render/validate.sh" "$SVC"; }
fails_with() { validate; [ "$status" -ne 0 ]; [[ "$output" == *"$1"* ]] || { echo "$output"; return 1; }; }

@test "a service without claims is valid" {
  rm -r "$SVC"/claims "$SVC"/*/claims
  yq -i 'del(.envFrom)' "$SVC/values.yaml"
  validate
  [ "$status" -eq 0 ]
  [[ "$output" == *"valid: nothing was deployed"* ]] || false
}

@test "the example service is valid, and nothing is written" {
  before="$(cd "$SVC" && find . | sort)"
  GITOPS_DIR="$BATS_TEST_TMPDIR/gitops" validate
  echo "$output"; [ "$status" -eq 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/gitops" ]
  [ "$(cd "$SVC" && find . | sort)" = "$before" ]
}

@test "input: symlinks, other file types, large files and an empty folder are rejected" {
  ln -s /etc/hosts "$SVC/production/link.yaml"; fails_with "link.yaml"
  rm "$SVC/production/link.yaml"
  touch "$SVC/.gitleaksignore"; fails_with ".gitleaksignore"
  rm "$SVC/.gitleaksignore"
  head -c 70000 /dev/zero | tr '\0' '#' >"$SVC/big.yaml"; fails_with "big.yaml"
  rm -r "$SVC"; mkdir "$SVC"; fails_with "example-api/ is empty"
  rmdir "$SVC"; ln -s "$INFRA/tenant/example-service/.stonekey/example-api" "$SVC"; fails_with "symlink"
}

@test "input: a folder that isn't in .stonekey/ is rejected, and the message says where it belongs" {
  mkdir "$BATS_TEST_TMPDIR/code"; SVC="$BATS_TEST_TMPDIR/code" fails_with "a service is a folder in .stonekey/"
}

@test "secrets: rejected, not printed, and the tenant can't switch the scan off" {
  printf '[allowlist]\npaths = [".*"]\n' >"$BATS_TEST_TMPDIR/.gitleaks.toml"
  TOKEN="$secret" yq -i '.env.TOKEN = strenv(TOKEN) | .env.TOKEN line_comment = "gitleaks:allow"' "$base"
  fails_with "secret"
  [[ "$output" == *".stonekey/example-api/values.yaml"* ]] || false
  [[ "$output" != *"$secret"* ]] || false
}

@test "values: an unknown key is rejected" {
  yq -i '.replicaCuont = 3' "$base"; fails_with "replicaCuont"
}

@test "image: one without a digest is rejected, as the clusters would refuse it" {
  yq -i 'del(.image.digest)' "$base"; fails_with "needs a digest"; [[ "$output" == *nginx* ]] || false
  yq -i '.image.digest = "sha256:abc"' "$base"; validate; [ "$status" -ne 0 ]
}

@test "manifests: a field Kubernetes doesn't know is rejected" {
  yq -i '.affinity.nodeAfinity = {}' "$base"; fails_with "nodeAfinity"
}

@test "claims: a wrong value or an unknown field is rejected" {
  claim="$SVC/claims/bucket.yaml"
  yq -i '.spec.lifecycle.retentionDays = 0' "$claim"; fails_with "retentionDays"
  yq -i '.spec.lifecycle = {"retentionDay": 30}' "$claim"; fails_with "retentionDay"
}

@test "output: objects in another namespace are rejected" {
  # No value can do this today, so use a chart that does.
  export CHART_DIR="$BATS_TEST_TMPDIR/chart"
  cp -R "$INFRA/charts/workload" "$CHART_DIR"
  sed -i.bak 's/{{- .Release.Namespace }}/someone-else/' "$CHART_DIR/templates/_helpers.tpl"
  fails_with "in namespace someone-else"
}
