#!/usr/bin/env bats
# LOCK files in the GitOps repo (docs/platform/locks.md), against the renderer and the bot-only repo.

setup() {
  INFRA="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
  T="$BATS_TEST_TMPDIR"; SVC="$T/svc"; mkdir -p "$SVC/deploy/base"
  export GITOPS_DIR="$T/gitops" CHART_DIR="$BATS_TEST_DIRNAME/fixtures/chart" TARGETS_DIR="$BATS_TEST_DIRNAME/fixtures/targets"
  export INVENTORY="$T/clusters.yaml" REGIONS="$T/regions.yaml"
  cat >"$REGIONS" <<'EOF'
regions:
  us-east:    { continents: [NA], failover: [eu-central], providers: { kind: us-east-1 } }
  eu-central: { continents: [EU], failover: [us-east],    providers: { kind: eu-central-1 } }
default: us-east
environments:
  development: { regions: [us-east] }
  production:  { regions: [us-east, eu-central] }
EOF
  cat >"$INVENTORY" <<'EOF'
clusters:
  - { provider: kind, role: mgmt, cluster: mgmt, git: "http://git.example/gitops" }
  - { provider: kind, env: development, region: us-east,    cluster: dev, target: local, hub: mgmt, storage: s3 }
  - { provider: kind, env: production,  region: us-east,    cluster: us,  target: local, hub: mgmt, storage: s3 }
  - { provider: kind, env: production,  region: eu-central, cluster: eu,  target: local, hub: mgmt, storage: s3 }
EOF
  printf 'apiVersion: backstage.io/v1alpha1\nkind: Component\nmetadata: { name: api, annotations: { stonekey.xyz/repository: team/a } }\n' >"$SVC/catalog-info.yaml"
  dev=clusters/kind/development/us-east/dev us=clusters/kind/production/us-east/us eu=clusters/kind/production/eu-central/eu
  deploy one; [ "$status" -eq 0 ]
}
deploy() { echo "logLevel: $1" >"$SVC/deploy/base/values.yaml"; run "$INFRA/platform/render/stonekey-render.sh" "$SVC"; }
runs() { yq '.data.logLevel' "$GITOPS_DIR/$1/team/a/api/workload.yaml"; }
all() { echo "$(runs $dev) $(runs $us) $(runs $eu)"; }
lock() { echo "${2-incident 42, ask Dana}" >"$GITOPS_DIR/$1/LOCK"; git -C "$GITOPS_DIR" add -A; git -C "$GITOPS_DIR" -c user.name=dana -c user.email=d@example.com commit -q -m lock; }

@test "a lock at each level holds its environment everywhere, deploys the others, and survives" {
  for at in clusters/kind/production clusters/kind/production/us-east $us $us/team $us/team/a $us/team/a/api; do
    lock "$at"; deploy "$(tr / - <<<"$at")"; echo "$at: $output"
    [ "$status" -eq 3 ]
    grep -qx "production held: locked at $at/LOCK (incident 42, ask Dana)" <<<"$output"
    [ "$(all)" = "$(tr / - <<<"$at") one one" ]
    [ -f "$GITOPS_DIR/$at/LOCK" ]
    [ -z "$(git -C "$GITOPS_DIR" status --porcelain)" ]
    rm "$GITOPS_DIR/$at/LOCK"
  done
}

@test "a lock on a provider or on everything holds every environment" {
  for at in clusters/kind .; do
    lock "$at"; deploy two; echo "$output"
    [ "$status" -eq 3 ]; [ "$(all)" = "one one one" ]
    rm "$GITOPS_DIR/$at/LOCK"
  done
}

@test "a lock without a reason still locks, and removing it deploys nothing by itself" {
  lock "$us" ""; deploy two; [ "$status" -eq 3 ]; [ "$(all)" = "two one one" ]
  rm "$GITOPS_DIR/$us/LOCK"; [ "$(all)" = "two one one" ]
  deploy two; [ "$status" -eq 0 ]; [ "$(all)" = "two two two" ]
}

@test "a deploy that changes nothing under the lock isn't affected" {
  lock clusters/kind/production; before="$(git -C "$GITOPS_DIR" rev-parse HEAD)"
  deploy one; echo "$output"; [ "$status" -eq 0 ]
  [ "$(git -C "$GITOPS_DIR" rev-parse HEAD)" = "$before" ]
}

@test "a service can't leave a locked cluster, and its lock outlives it when it may" {
  lock "$eu/team/a/api"
  mkdir -p "$SVC/deploy/env/production"
  echo 'placement: { regions: [us-east], regionalUnlock: test }' >"$SVC/deploy/env/production/values.yaml"
  deploy one; echo "$output"; [ "$status" -eq 3 ]; [ "$(all)" = "one one one" ]
  [ -f "$GITOPS_DIR/$eu/_cluster/tenants/team--a/_tenant.yaml" ]
  rm "$GITOPS_DIR/$eu/team/a/api/LOCK"; lock "$dev/team"
  deploy one; [ "$status" -eq 0 ]; [ ! -e "$GITOPS_DIR/$eu/team" ]; [ -f "$GITOPS_DIR/$dev/team/LOCK" ]
}

@test "people may commit a LOCK and nothing else" {
  as_dana() { git -C "$GITOPS_DIR" add -A; run git -C "$GITOPS_DIR" -c user.name=dana -c user.email=d@example.com commit -q -m x; }
  echo why >"$GITOPS_DIR/$us/LOCK"; as_dana; [ "$status" -eq 0 ]
  echo x >"$GITOPS_DIR/$us/BLOCK"; as_dana; [ "$status" -ne 0 ]
  echo why >"$GITOPS_DIR/$eu/LOCK"; as_dana; [ "$status" -ne 0 ]
}
