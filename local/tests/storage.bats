#!/usr/bin/env bats
# The local storage as `make up-hub` starts it (local/scripts/storage.sh), under other names and on its own network.

setup() {
  export PREFIX="stonekey-test-$$-" NETWORK="stonekey-test-$$"; RUNTIME="${KIND_EXPERIMENTAL_PROVIDER:-docker}"
  storage="$BATS_TEST_DIRNAME/../scripts/storage.sh"; "$RUNTIME" network create "$NETWORK" >/dev/null
  # shellcheck source=/dev/null
  . "$BATS_TEST_DIRNAME/../storage/garage.env"
}
teardown() { "$storage" down; "$RUNTIME" network rm "$NETWORK" >/dev/null; }

s3() { # <name:port> <region> <arguments...>
  local at="$1" region="$2"; shift 2
  "$RUNTIME" run --rm --network "$NETWORK" -e AWS_ENDPOINT_URL="http://$PREFIX$at" -e AWS_DEFAULT_REGION="$region" -e AWS_ACCESS_KEY_ID="$GARAGE_DEFAULT_ACCESS_KEY" \
    -e AWS_SECRET_ACCESS_KEY="$GARAGE_DEFAULT_SECRET_KEY" docker.io/amazon/aws-cli:2.43.7 "$@"
}

@test "storage: both keep a file when started again, and Garage also when its container is lost" {
  # Our own build of the AWS stand-in, in the registry `make up` starts. CI's offline tests have neither.
  image="${REGISTRY:-localhost:5050}/stonekey/aws-emulator:$(awk -F': ' '$1 == "tag" { print $2 }' "$BATS_TEST_DIRNAME/../images/aws-emulator/VERSION.lock")"
  "$RUNTIME" image inspect "$image" >/dev/null 2>&1 || "$RUNTIME" pull -q "$image" >/dev/null 2>&1 || skip "no $image here: run make up first"
  "$storage" up; "$storage" up
  for at in "aws-emulator:4566 eu-west-1" "s3-compatible:3900 eu-central-1"; do
    # shellcheck disable=SC2086
    set -- $at; s3 "$1" "$2" s3 mb s3://kept; s3 "$1" "$2" s3api put-object --bucket kept --key file --body /etc/hostname >/dev/null
  done
  "$storage" up
  s3 aws-emulator:4566 eu-west-1 s3 ls s3://kept | grep -q file
  "$RUNTIME" rm -f "${PREFIX}s3-compatible" >/dev/null; "$storage" up
  s3 s3-compatible:3900 eu-central-1 s3 ls s3://kept | grep -q file
  [ -z "$("$RUNTIME" port "${PREFIX}aws-emulator")$("$RUNTIME" port "${PREFIX}s3-compatible")" ] || { echo "open on this machine"; return 1; }
}
