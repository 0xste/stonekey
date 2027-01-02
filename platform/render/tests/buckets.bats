#!/usr/bin/env bats
# A bucket stands on its own, and claims only point at it (docs/platform/moving-buckets.md). Whatever deletes or changes a
# bucket's file deletes real data, so these say when that may happen.
load fixtures/service

setup() { service; dir="$GITOPS_DIR/clusters/kind/production/us-east/_buckets"; }
file() { ls "$dir"/*.yaml; }

@test "buckets: moving a service to another cluster changes its claim, and not one byte of its bucket" {
  render; [ "$status" -eq 0 ]
  before="$(file; cat "$(file)")"; [ -f "$(out kind/production/us-east/loc-us)/claims/bucket.yaml" ]
  sed -i.bak 's/cluster: loc-us, /cluster: loc-new,/' "$INVENTORY"
  render; [ "$status" -eq 0 ]
  [ ! -e "$(out kind/production/us-east/loc-us)" ]
  [ "$(yq .metadata.name "$(out kind/production/us-east/loc-new)/claims/bucket.yaml")" = loc-new--assets ]
  [ "$(file; cat "$(file)")" = "$before" ]
}

@test "buckets: one for each region, named after its tenant, in a namespace no tenant has" {
  render
  [ "$(find "$GITOPS_DIR/clusters" -path '*/_buckets/*' | wc -l)" -eq 6 ]
  [ "$(yq '.kind + " " + .metadata.namespace + " " + .spec.providerRegion + " " + .spec.lifecycle.retentionDays' "$(file)")" = "StoredBucket stonekey-buckets us-east-1 30" ]
  [ "$(yq '.metadata.labels | [."stonekey.xyz/tenant", ."stonekey.xyz/service", ."stonekey.xyz/logical-name", ."stonekey.xyz/environment", ."stonekey.xyz/region"] | join(" ")' "$(file)")" = "team--a api assets production us-east" ]
  [ "$(yq .metadata.name "$(file)")" = "$(basename "$(file)" .yaml)" ]
  [[ "$(basename "$(file)")" =~ ^team-a-assets-[0-9a-f]{8}\.yaml$ ]] || false
}

@test "buckets: removing the claim marks only that service's bucket, and claiming again makes it what it was" {
  render; before="$(file; cat "$(file)")"; mine="$(file)"; cp "$(file)" "$dir/other.yaml"; sed -i.bak 's/^# Bucket .*/# Bucket assets of team--b\/api/' "$dir/other.yaml"; rm "$dir/other.yaml.bak"
  mv "$SVC/claims/bucket.yaml" "$BATS_TEST_TMPDIR/claim"
  render; [ "$status" -eq 0 ]
  [ "$(yq '.metadata.annotations."stonekey.xyz/unclaimed"' "$mine")" = true ]; [ "$(yq .metadata.annotations "$dir/other.yaml")" = null ]
  rm "$dir/other.yaml"; mv "$BATS_TEST_TMPDIR/claim" "$SVC/claims/bucket.yaml"
  render; [ "$status" -eq 0 ]
  [ "$(file; cat "$(file)")" = "$before" ]
}

@test "buckets: one keeps its name, even if we would name it differently today" {
  render; mv "$(file)" "$dir/an-older-name.yaml"
  render; [ "$status" -eq 0 ]
  [ "$(file)" = "$dir/an-older-name.yaml" ]
  [ "$(yq .metadata.name "$(file)")" = an-older-name ]
}

@test "buckets: a lock on the environment keeps a bucket whose claim is gone" {
  render; before="$(file)"; echo "outage" >"$GITOPS_DIR/clusters/kind/production/LOCK"
  rm "$SVC/claims/bucket.yaml"
  render; [ "$status" -eq 3 ]
  [ "$(file)" = "$before" ]
}

@test "buckets: names follow the rules of S3 and Google, and never change" {
  . "$INFRA/platform/render/shared.sh"
  [ "$(bucket_id eks production eu-central example-tenant assets)" = example-tenant-assets-e77d0928 ]
  [ "$(bucket_id eks production us-east example-tenant assets)" = example-tenant-assets-e2393125 ]
  [[ "$(bucket_id eks production us-east google--shop a.b)" == ggl-shop-a-b-* ]] || false
  [[ "$(bucket_id eks production us-east sthree--shop x)" == sk-sthree-shop-x-* ]] || false
  long="$(printf 'a%.0s' {1..60})"; id="$(bucket_id eks production us-east "$long" x)"
  [ "$(bucket_id gke production us-east example-tenant assets)" != "$(bucket_id eks production us-east example-tenant assets)" ]
  [ "${#id}" -eq 63 ]; [ "$id" != "$(bucket_id eks production us-east "$long" y)" ]
}
