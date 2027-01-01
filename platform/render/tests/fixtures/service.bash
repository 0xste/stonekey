# A made-up tenant, inventory and chart, for the tests that render a service.
# The service's general values, for a service that runs everywhere.
values() { printf 'placement: { providers: ["*"] }\n%s\n' "$1" >"$SVC/values.yaml"; }
service() {
  INFRA="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
  T="$BATS_TEST_TMPDIR"
  export GITOPS_DIR="$T/gitops" CHART_DIR="$BATS_TEST_DIRNAME/fixtures/chart"
  export TARGETS_DIR="$BATS_TEST_DIRNAME/fixtures/targets"
  export INVENTORY="$T/clusters.yaml" REGIONS="$T/regions.yaml" QUOTAS="$T/quotas.yaml"
  cat >"$REGIONS" <<'EOF'
regions:
  us-east:    { continents: [NA], failover: [eu-central], providers: { eks: us-east-1,    kind: us-east-1 } }
  eu-central: { continents: [EU], failover: [us-east],    providers: { eks: eu-central-1, kind: eu-central-1 } }
  eu-west:    { continents: [],   failover: [eu-central], providers: { eks: eu-west-1,    kind: eu-west-1 } }
default: us-east
environments:
  development: { regions: [eu-west] }
  production:  { regions: [us-east, eu-central] }
EOF
  cat >"$QUOTAS" <<'EOF'
environments:
  development: { cpu: 2, memory: 2Gi, pods: 10 }
  production:  { cpu: 4, memory: 4Gi, pods: 20 }
tenants: {}
EOF
  cat >"$INVENTORY" <<'EOF'
clusters:
  - { provider: kind, role: mgmt, cluster: loc-mgmt, git: "http://git.example/gitops" }
  - { provider: gke, role: mgmt, cluster: hub, git: "https://git.example/gitops" }
  - { provider: eks,   env: development, region: eu-west,    cluster: eks-dev,  target: eks, hub: hub, storage: s3 }
  - { provider: eks,   env: production,  region: us-east,    cluster: eks-us,   target: eks, hub: hub, storage: s3 }
  - { provider: eks,   env: production,  region: eu-central, cluster: eks-eu,   target: eks, hub: hub, storage: s3 }
  - { provider: kind, env: development, region: eu-west,    cluster: loc-dev,  target: local, hub: loc-mgmt, storage: s3 }
  - { provider: kind, env: production,  region: us-east,    cluster: loc-us,   target: local, hub: loc-mgmt, storage: s3 }
  - { provider: kind, env: production,  region: eu-central, cluster: loc-eu,   target: local, hub: loc-mgmt, storage: s3-compatible }
EOF
  SVC="$T/.stonekey/api"; mkdir -p "$SVC/claims"; export REPOSITORY=Team/a
  values 'logLevel: info'
  for e in development production; do mkdir "$SVC/$e"; : >"$SVC/$e/values.yaml"; done
  printf 'apiVersion: platform.stonekey.xyz/v1alpha1\nkind: Bucket\nmetadata: { name: assets }\nspec: { lifecycle: { retentionDays: 30 } }\n' \
    >"$SVC/claims/bucket.yaml"
}

render() { run "$INFRA/platform/render/stonekey-render.sh" "$SVC"; }
out() { echo "$GITOPS_DIR/clusters/$1/team/a/api"; }
val() { yq ".data.$2" "$(out "$1")/workload.yaml"; }
envdir() { mkdir -p "$SVC/$1"; printf '%s\n' "$2" >>"$SVC/$1/values.yaml"; }
