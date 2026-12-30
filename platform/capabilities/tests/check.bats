#!/usr/bin/env bats
# What check.sh accepts and refuses (docs/platform/capabilities.md), tried on broken copies of Bucket.

setup() {
  INFRA="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
  R="$BATS_TEST_TMPDIR/repo"; mkdir -p "$R/platform"
  cp -R "$INFRA/capabilities" "$R/"
  cp -R "$INFRA"/platform/{capabilities,inventory} "$R/platform/"
  form="$R/capabilities/bucket/capability.yaml"
}
check() { run "$R/platform/capabilities/check.sh" bucket; }
refuses() { # <text in the message>
  check; echo "$output"
  [ "$status" -ne 0 ]; [[ "$output" == *"$1"* ]] || false
}
form() { cp "$INFRA/capabilities/bucket/capability.yaml" "$form"; yq -i "$1" "$form"; }

@test "every capability in the repository passes its check" {
  for d in "$INFRA"/capabilities/*/; do "$INFRA/platform/capabilities/check.sh" "$(basename "$d")"; done
}

@test "form: a missing or half an answer is refused" {
  for q in isolation security compliance recovery geo removal cost; do form "del(.answers.$q)"; refuses "$q"; done
  form '.answers.geo = {}'; refuses "/answers/geo"
  form '.answers.geo = {"notApplicable": ""}'; refuses "/answers/geo"
  form '.answers.geo = {"supported": "Yes."}'; refuses "/answers/geo"
  form '.answers.geo.supported = "Yes, and not proven."'; refuses "/answers/geo"
  form 'del(.owners)'; refuses owners
  form 'del(.platforms.eks.why)'; refuses why
  form '.extra = 1'; refuses extra
}

@test "form: a check that isn't there proves nothing" {
  form '.answers.cost = {"supported": "There is a limit.", "check": {"file": "platform/capabilities/tests/check.bats", "name": "a check that is not there, " + "really"}}'
  refuses "answers.cost: no check"
  form '.answers.cost = {"supported": "There is a limit.", "check": {"file": "platform/capabilities/tests/gone.bats", "name": "form:"}}'; refuses "answers.cost: no check"
  form '.answers.cost = {"supported": "There is a limit.", "check": {"file": "platform/capabilities/tests/check.bats", "name": "a check that isn'"'"'t there proves nothing"}}'
  check; [ "$status" -eq 0 ]
}

@test "form: what isn't proven yet is said, and keeps it from being stable" {
  check; [ "$status" -eq 0 ]; [[ "$output" == *"can't be stable: isolation"* ]] || false
  form '.stage = "stable"'; refuses "it can't be stable, as this isn't proven yet: isolation"
  form '.stage = "stable" | .answers[] = {"notApplicable": "Only for this test."}'; check; [ "$status" -eq 0 ]
}

@test "form: only its own name, and platforms we have" {
  form '.metadata.name = "other"'; refuses "metadata.name must be"
  form '.platforms.mars = .platforms.kind'; refuses "platform 'mars' has no cluster"
}
