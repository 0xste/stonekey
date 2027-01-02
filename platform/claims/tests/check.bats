#!/usr/bin/env bats
# What check.sh accepts and refuses (docs/platform/claims.md), tried on broken copies of Bucket.

setup() {
  INFRA="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
  R="$BATS_TEST_TMPDIR/repo"; mkdir -p "$R/platform" "$R/tenant" "$R/local"
  cp -R "$INFRA/claims" "$R/"
  cp -R "$INFRA"/platform/{claims,inventory,render,targets} "$R/platform/"
  cp -R "$INFRA/tenant/example-service" "$R/tenant/"; cp -R "$INFRA/charts" "$R/"; cp -R "$INFRA"/local/{scripts,storage} "$R/local/"
  # One production cluster for each provider, which is quicker.
  yq -i '.clusters |= map(select(.role == "mgmt" or (.cluster | test("^(eks-prod-use1|gke-prod-euc1|rke2-prod-euc1|local-prod-eu1)$"))))' "$R/platform/inventory/clusters.yaml"
  yq -i '.environments |= pick(["production"])' "$R/platform/inventory/regions.yaml"
  rm -rf "$R"/tenant/example-service/.stonekey/example-api/{acceptance,beta,development}
  bucket="$R/claims/bucket"; form="$bucket/form.yaml"
}
check() { run "$R/platform/claims/check.sh" bucket; }
refuses() { # <texts in the message>
  check; echo "$output"
  [ "$status" -ne 0 ]; for text in "$@"; do [[ "$output" == *"$text"* ]] || { echo "NOT SAID: $text"; return 1; }; done
}
change() { # <file> <text> <new text>: every place it is in
  grep -qF -- "$2" "$1"; FROM="$2" TO="$3" perl -0pi -e 's/\Q$ENV{FROM}\E/$ENV{TO}/g' "$1"
}
postgres() { # the clusters a database can be on, as production refuses it
  form="$R/claims/postgres/form.yaml"; cp "$INFRA"/platform/inventory/{clusters,regions}.yaml "$R/platform/inventory/"
  cp -R "$INFRA/tenant/example-service/.stonekey" "$R/tenant/example-service/"
}
form() { cp "$INFRA/claims/bucket/form.yaml" "$form"; yq -i "$1" "$form"; }

@test "every kind of claim in the repository passes its check" {
  # Secret is older than the form. Everything new needs one.
  for d in "$INFRA"/claims/*/; do [ "$(basename "$d")" != secret ] || continue; "$INFRA/platform/claims/check.sh" "$(basename "$d")"; done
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
  form '.answers.cost = {"supported": "There is a limit.", "check": {"file": "platform/claims/tests/check.bats", "name": "a check that is not there, " + "really"}}'
  refuses "answers.cost: no check"
  form '.answers.cost = {"supported": "There is a limit.", "check": {"file": "platform/claims/tests/gone.bats", "name": "form:"}}'; refuses "answers.cost: no check"
  form '.answers.cost = {"supported": "There is a limit.", "check": {"file": "platform/claims/tests/check.bats", "name": "a check that isn'"'"'t there proves nothing"}}'
  check; [ "$status" -eq 0 ]
}

@test "form: what isn't proven yet is said, and keeps it from being stable" {
  check; [ "$status" -eq 0 ]; [[ "$output" == *"can't be stable: isolation"* ]] || false
  form '.stage = "stable"'; refuses "it can't be stable, as this isn't proven yet: isolation"
  form '.stage = "stable" | .answers[] = {"notApplicable": "Only for this test."}'; check; [ "$status" -eq 0 ]
  form '.stage = "stable" | .answers[] = {"notApplicable": "Only for this test."} | .notInProduction = "Because."'; refuses "notInProduction has to go"
}

@test "form: what isn't stable says why production refuses it" {
  postgres; yq -i 'del(.notInProduction)' "$form"
  run "$R/platform/claims/check.sh" postgres; [ "$status" -ne 0 ]; [[ "$output" == *"needs notInProduction"* ]] || false
}

@test "form: only its own name, and platforms we have" {
  form '.metadata.name = "other"'; refuses "metadata.name must be"
  form '.platforms.mars = .platforms.kind'; refuses "platform 'mars' has no cluster"
}

@test "makes: a kind it doesn't declare is refused, also where no example gets to" {
  change "$bucket/composition.yaml" '            {{- if eq $storage "s3" }}' '            ---
            apiVersion: sqs.aws.m.upbound.io/v1beta1
            kind: Queue
            metadata: { name: {{ $xrName }} }
            {{- if eq $name "never" }}
            ---
            apiVersion: sns.aws.m.upbound.io/v1beta1
            kind: Topic
            metadata: { name: {{ $xrName }} }
            {{- end }}
            {{- if eq $storage "s3" }}'
  yq -i '.makes += "s3.aws.m.upbound.io/v1beta1 BucketNotification"' "$form"
  refuses "makes 'sqs.aws.m.upbound.io/v1beta1 Queue'" "doesn't declare: Queue,Topic" "declares 's3.aws.m.upbound.io/v1beta1 BucketNotification', but no example makes it"
}

@test "rights: wider than it declares is refused, on every cloud" {
  change "$bucket/composition.yaml" '"s3:GetObject"' '"s3:*"'
  change "$bucket/composition.yaml" 'arn:aws:s3:::{{ $id }}"' 'arn:aws:s3:::*"'
  change "$bucket/composition.yaml" 'roles/storage.objectUser' 'roles/storage.admin'
  refuses "'<cluster>--<service>: s3:* on arn:aws:s3:::<StoredBucket>/*'" "s3:ListBucket on arn:aws:s3:::*'" "roles/storage.admin on <StoredBucket>'"
  cp "$INFRA/claims/bucket/composition.yaml" "$bucket/"
  sed -i.bak 's#member: principal:.*#member: allUsers#; s#name: {{ $cluster }}--{{ $service }}#name: everyone#' "$bucket/composition.yaml"; rm "$bucket/composition.yaml.bak"
  refuses "'allUsers: roles/storage.objectUser on <StoredBucket>'" "'everyone: s3:GetObject"
}

@test "rights: what the check can't read is refused, even when it is declared" {
  change "$bucket/composition.yaml" '"Action": "s3:ListBucket",' '"Action": "s3:ListBucket", "Condition": {},'
  change "$bucket/composition.yaml" '                  apiVersion: v1
                  kind: ConfigMap' '                  apiVersion: rbac.authorization.k8s.io/v1
                  kind: ClusterRole'
  change "$bucket/composition.yaml" '                    namespace: {{ $ns }}
' ''
  form '.makes += "rbac.authorization.k8s.io/v1 ClusterRole"'
  refuses "can't read what these give" "ClusterRole,RolePolicy with Allow Condition" "outside the tenant's namespaces: ClusterRole"
}

@test "rights: a wider way in to a database is refused, and so is a field that the check doesn't know" {
  postgres; f="$R/claims/postgres/composition.yaml"
  wider() { # <what it is> <text> <new text> <what the check says>
    cp "$INFRA/claims/postgres/composition.yaml" "$f"; change "$f" "$2" "$3"
    run "$R/platform/claims/check.sh" postgres; [ "$status" -ne 0 ] && [[ "$output" == *"$4"* ]] || { echo "$1: $output"; return 1; }
  }
  wider "every service of the team" ', app.kubernetes.io/instance: {{ $service }} } }]' ' } }]' "/: 5432/TCP on"
  wider "a second way in" "                        toPorts: [{" "                        toPorts: []
                      - fromEntities: [cluster]
                        toPorts: [{" "CiliumNetworkPolicy with fromEntities"
  wider "another service's sign-in" 'boundSubject: system:serviceaccount:{{ $ns }}:{{ $service }}' 'boundSubject: system:serviceaccount:{{ $ns }}:web' "system:serviceaccount:<tenant>:web"
  wider "a sign-in by pattern" 'userClaim: sub' 'userClaim: sub
                boundClaims: { sub: "*" }' "AuthBackendRole with boundClaims"
  wider "every certificate" '/issue/{{ $login }}" {' '/issue/*" {' "Policy with path"
  wider "a second rule" 'capabilities = ["update"] }' 'capabilities = ["update"] }
                  path "sys/*" { capabilities = ["sudo"] }' "Policy with path"
  wider "a certificate for any name" 'enforceHostnames: false' 'enforceHostnames: false
                allowAnyName: true' "SecretBackendRole with allowAnyName"
  wider "a certificate for a server" 'serverFlag: false' 'serverFlag: true' ": server on"
  wider "an administrator" 'inRoles: [app],' 'inRoles: [app, pg_read_all_data],' ": pg_read_all_data on"
  wider "another sort of administrator" 'inRoles: [app],' 'inRoles: [app], superuser: true,' "DatabaseRole with superuser"
}

@test "settings: one that only some platforms have, or no example uses, is refused" {
  change "$bucket/stored-bucket/composition-gcs.yaml" 'dig "spec" "lifecycle" "retentionDays" 0 $xr' '0'
  refuses "spec.lifecycle.retentionDays changes nothing on: gke-prod-euc1"
  yq -i '.spec.versions[0].schema.openAPIV3Schema.properties.spec.properties.size = {"type": "integer"}' "$bucket/definition.yaml"
  refuses "examples/everything.yaml doesn't set spec.size"
}

@test "examples: an invalid one, and a platform without a composition, are refused" {
  rm "$bucket/stored-bucket/composition-gcs.yaml"; refuses "0 compositions for platform.stonekey.xyz/v1alpha1/StoredBucket with stonekey.xyz/storage=gcs"
  yq -i '.spec.lifecycle.retentionDays = 0' "$bucket/examples/everything.yaml"; refuses "retentionDays"
  rm "$bucket/examples/smallest.yaml"; refuses "no examples/smallest.yaml"
}

@test "compose: makes what Crossplane makes, for every reviewed output of make test-crossplane" {
  W="$BATS_TEST_TMPDIR/work"; mkdir "$W"
  expected="$INFRA/platform/hub/crossplane/tests/expected"; n=0
  buckets=("$expected"/*-{lifecycle,minimal,dotted-name}.yaml) # a Postgres database is in there too
  ours='select(.apiVersion == "platform.stonekey.xyz/v1alpha1")'
  for f in "${buckets[@]}"; do
    c="$(yq "$ours"' | select(.kind == "Bucket") | .metadata.labels."stonekey.xyz/cluster"' "$f")"; to="$W/xrs/$c/$(basename "$f" .yaml)"; mkdir -p "$to"
    for k in Bucket StoredBucket; do yq "$ours"' | select(.kind == "'$k'") | del(.status)' "$f" >"$to/$k.yaml"; done
  done
  "$INFRA/platform/claims/compose.sh" "$INFRA/claims/bucket" "$W"
  # Crossplane adds the namespace, a label, and its own name for the annotation.
  same='[select(.apiVersion != "platform.stonekey.xyz/v1alpha1") | del(.metadata.namespace, .metadata.labels, .metadata.annotations."crossplane.io/composition-resource-name",
    .metadata.annotations."gotemplating.fn.crossplane.io/composition-resource-name", .metadata.annotations."gotemplating.fn.crossplane.io/ready")
    | del(.metadata | select(.annotations | length == 0) | .annotations)] | sort_by(.kind) | sort_keys(..)'
  for f in "${buckets[@]}"; do
    diff <(yq ea -o=json "$same" "$f") <(yq ea -o=json "$same" "$W"/made/*/"$(basename "$f" .yaml)"/*.yaml); n=$((n + 1))
  done
  [ "$n" -gt 0 ]
}

@test "make claim: every answer is open, so the check fails until they are filled in" {
  new() { run "$R/platform/claims/new.sh" "$@"; }
  new queue; [ "$status" -eq 0 ]
  run "$R/platform/claims/check.sh" queue; echo "$output"; [ "$status" -ne 0 ]
  for q in isolation security compliance recovery geo removal cost; do [[ "$output" == *"/answers/$q"* ]] || false; done
  new queue; [ "$status" -ne 0 ]; [[ "$output" == *"claims/queue is already there"* ]] || false
  new ../queue; [ "$status" -ne 0 ]
  new; [ "$status" -ne 0 ]
}
