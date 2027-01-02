#!/usr/bin/env bash
# A throwaway tenant on one local cluster: it can't reach outside its own area, even with files the
# renderer would never write, Kyverno refuses or reports what breaks a policy, and removing it leaves nothing behind.
#
#   tenant-e2e.sh <workload-context> <hub-context>
set -euo pipefail
ctx="${1:?usage: tenant-e2e.sh <workload-context> <hub-context>}"
hub="${2:?usage: tenant-e2e.sh <workload-context> <hub-context>}"
cluster="${ctx#kind-}"
infra="$(cd "$(dirname "$0")/../.." && pwd)"
export GITOPS_DIR="${GITOPS_DIR:-$infra/build/gitops}"
# shellcheck source=gitops-init.sh
. "$infra/local/scripts/gitops-init.sh"
k() { kubectl --context "$ctx" "$@"; }   # workload cluster
h() { kubectl --context "$hub" "$@"; }   # hub
AWSCLI_IMAGE="docker.io/amazon/aws-cli:2.43.7"
. "$(dirname "$0")/restricted.sh"
repo=e2e/throwaway ns=e2e--throwaway bad="stonekey-e2e-intruder"
fail=0
ok()  { echo "  ok    $*"; }
bad() { echo "  FAIL  $*"; fail=1; }
wait_for() { # <seconds> <command...>
  local t0; t0=$(date +%s)
  until "${@:2}" >/dev/null 2>&1; do [ $(($(date +%s) - t0)) -lt "$1" ] || return 1; sleep 3; done
}
# Checks that don't depend on each other overlap: meanwhile <name> <function> starts one, finish <name> waits and prints it.
side="$(mktemp -d)"
meanwhile() { ( fail=0; "$2"; exit "$fail" ) >"$side/$1" 2>&1 & eval "$1=$!"; }
finish() { local pid="${!1}"; wait "$pid" || fail=1; cat "$side/$1"; eval "$1="; }
absent() { local left; left="$("$@" --ignore-not-found -o name)" && [ -z "$left" ]; } # no answer is not "gone"
apps() { h -n argocd get applications -l "stonekey.xyz/cluster=$cluster,stonekey.xyz/namespace=$ns" "$@"; }
stored() { h -n stonekey-buckets get storedbuckets.platform.stonekey.xyz -l "stonekey.xyz/tenant=$ns" "$@"; }   # its bucket itself
remove() {
  kill ${dex:+"$dex"} ${forward:+"$forward"} ${permissions:+"$permissions"} ${policies:+"$policies"} ${rotation:+"$rotation"} ${recovery:+"$recovery"} 2>/dev/null || true
  rm -rf "$GITOPS_DIR"/clusters/kind/*/*/*/"$repo" "$GITOPS_DIR"/clusters/kind/*/*/*/_cluster/tenants/"$ns" \
    "$GITOPS_DIR"/clusters/_hub/*/tenants/"$ns" "$GITOPS_DIR"/clusters/{_hub/*,kind/*/*/*/_cluster}/tenants/*/"$bad.yaml"
  { grep -lE "^# Bucket [^ ]+ of $ns/" /dev/null "$GITOPS_DIR"/clusters/kind/*/*/_buckets/*.yaml || true; } | xargs rm -f
  [ -z "${opened:-}" ] || cp "$original" "$opened"
  h -n kube-system delete pod "$bad" --ignore-not-found --wait=false >/dev/null
  h -n aws-emulator delete pod "$bad" --ignore-not-found --wait=false >/dev/null
  commit_as_bot "$GITOPS_DIR" "e2e: remove tenant $repo" >/dev/null
}
# Adding a tenant while Argo CD still removes it blocks both: its project waits for the new applications to go.
gone() { absent h -n argocd get appproject "$ns" "$ns.claims" && [ -z "$(apps -o name)" ] && absent k get ns "$ns" && absent stored; }
wait_for 300 gone || { bad "an earlier $repo is still being removed"; exit 1; }
trap remove EXIT
# One that runs the example too: the checks compare the two services. On a new cluster it may still be on its way.
find_other() { other="$(k get deploy -A -l app.kubernetes.io/instance=example-api -o jsonpath='{range .items[*]}{.metadata.namespace}{"\n"}{end}' | grep -vx -- "$ns" | head -1)" && [ -n "$other" ]; }
wait_for 300 find_other || { bad "no other tenant to attack"; exit 1; }

echo "== a new tenant, $repo, on $cluster"
# The example service, with a secret as well. Its value is entered later, so it can't start yet.
copy="$(mktemp -d)"; cp -R "$infra/tenant/example-service/.stonekey" "$copy/"
printf 'apiVersion: platform.stonekey.xyz/v1alpha1\nkind: Secret\nmetadata: { name: db }\nspec: { keys: [DB_PASSWORD] }\n' >"$copy/.stonekey/example-api/claims/secret.yaml"
# A team owns the repository, and one person only this service.
printf '* @example-org/payments\n/.stonekey/example-api/ @example-owner\n' >"$copy/CODEOWNERS"
REPOSITORY="$repo" PROVIDERS=kind "$infra/platform/render/stonekey-render.sh" "$copy/.stonekey/example-api" >/dev/null
rm -rf "$copy"
env="$(h get environmentconfigs.apiextensions.crossplane.io "$cluster" -o jsonpath='{.data.env}')"
at="$ns/example-api/$env/db"   # where its value goes in OpenBao
bao() { h -n openbao exec deploy/openbao -- bao "$@"; }
bao kv metadata delete "secret/$at" >/dev/null   # a run that was stopped leaves its value
claim() { h -n "$ns" get secrets.platform.stonekey.xyz "$cluster--db" -o jsonpath="$1"; }
waits() { # the claim is ready, and its pods can't start: there is no value yet
  [ "$(claim '{.status.path}={.status.conditions[?(@.type=="Ready")].status}')" = "$at=True" ] &&
    [ -z "$(k -n "$ns" get pods --field-selector status.phase=Running -o name)" ] &&
    grep -q DB_PASSWORD <<<"$(k -n "$ns" get events --field-selector reason=FailedMount -o jsonpath='{.items[*].message}')"
}
if wait_for 180 waits; then ok "its secret claim says where to enter the value, and its pods wait for it"; else bad "the secret claim: $(claim '{.status}'), $(k -n "$ns" get pods --no-headers)"; fi
# One more pod like them, left alone until the end. It has another label, so the Deployment doesn't take it over.
k -n "$ns" get pods -l app.kubernetes.io/instance=example-api -o json |
  B="$bad" yq -p json '.items[0] | {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": strenv(B), "namespace": .metadata.namespace, "labels": {"e2e": strenv(B)}}, "spec": .spec} | del(.spec.nodeName)' |
  k apply -f - >/dev/null

echo "== who can enter it"
# The way a person does it: OpenBao's page sends them to Dex, they sign in, and come back with a code.
kubectl --context "$hub" -n dex port-forward svc/dex 15556:5556 >/dev/null 2>&1 & dex=$!   # not h: kill would miss kubectl
signs_in() { # <person> <role>: their OpenBao token, or nothing
  local jar url page back
  jar="$(mktemp)"
  url="$(bao write -field=auth_url auth/oidc/oidc/auth_url role="$2" redirect_uri=http://localhost:8200/ui/vault/auth/oidc/oidc/callback 2>/dev/null)"
  web() { curl -s -L -m 10 -c "$jar" -b "$jar" --connect-to dex.localhost:5556:127.0.0.1:15556 "$@"; }
  page="$(web -o /dev/null -w '%{url_effective}' "$url&connector_id=local")"   # with GitHub set up too, Dex would ask which
  back="$(web -o /dev/null -w '%{url_effective}' --connect-to localhost:8200:127.0.0.1:1 --data-urlencode "login=$1@example.com" --data-urlencode password=local-only "$page" || true)"
  rm -f "$jar"
  bao read -field=token auth/oidc/oidc/callback "state=$(sed -n 's/.*[?&]state=\([^&]*\).*/\1/p' <<<"$back")" "code=$(sed -n 's/.*[?&]code=\([^&]*\).*/\1/p' <<<"$back")" 2>/dev/null || true
}
as() { h -n openbao exec deploy/openbao -- env BAO_TOKEN="$1" bao "${@:2}" 2>&1 || true; }
roles() { h -n "$ns" wait authbackendroles.jwt.vault.m.upbound.io --all --for=condition=Ready --timeout=60s; }
wait_for 60 roles || bad "its owners have no way in: $(h -n "$ns" get authbackendroles.jwt.vault.m.upbound.io)"
owner="$(signs_in owner "$ns--example-api")"; member="$(signs_in member "$ns.team")"
as "$owner" kv put "secret/$at" DB_PASSWORD=wrong >/dev/null
as "$member" kv patch -method=patch "secret/$at" DB_PASSWORD=first >/dev/null
if [ "$(bao kv get -field=DB_PASSWORD "secret/$at")" = first ]; then ok "the owner of its folder in CODEOWNERS signs in and enters it, and one of the team that owns the repository changes it"
else bad "its owners could not enter it (signed in: ${owner:+owner} ${member:+member})"; fi
denied() { if grep -q "permission denied" <<<"$(as "$owner" "${@:2}")"; then ok "refused: $1"; else bad "an owner can: $1"; fi; }
denied "reading the value back" kv get "secret/$at"
denied "entering another tenant's" kv put "secret/other--tenant/example-api/$env/db" DB_PASSWORD=x
denied "entering another service's, in its repository" kv put "secret/$ns/another/$env/db" DB_PASSWORD=x
if [ "$(as "$member" kv put "secret/$ns/another/$env/db" DB_PASSWORD=x | grep -c "permission denied")" = 0 ]; then ok "the owners of the repository enter it for every service"; else bad "the owners of the repository can't enter another service's"; fi
bao kv metadata delete "secret/$ns/another/$env/db" >/dev/null
denied "removing it for good" kv metadata delete "secret/$at"
if [ -z "$(signs_in stranger "$ns--example-api")$(signs_in stranger "$ns.team")" ]; then ok "refused: someone who doesn't own it"; else bad "a stranger can sign in to it"; fi
if [ -z "$(signs_in owner "$ns.team")" ]; then ok "refused: the service's owner, for the whole repository"; else bad "a service's owner can sign in for the whole repository"; fi
if ! kill "$dex"; then bad "the connection to Dex was lost, so nobody was really refused"; fi; wait "$dex" 2>/dev/null || true; dex=""
log="$(h -n openbao logs deploy/openbao --since=10m)"
if grep '"operation":"patch"' <<<"$log" | grep -F "\"path\":\"secret/data/$at\"" | grep -c example-member >/dev/null && ! grep -q '"wrong"' <<<"$log"; then ok "the log says who changed it, not to what"
else bad "the change is not in the log, or its value is"; fi
# And in the audit trail, next to the sign-in. Both are looked for as the platform team would, in Loki.
logged() { grep -q '"values"' <<<"$(h -n telemetry exec deploy/grafana -c grafana -- curl -s -m 10 -G -H "X-Scope-OrgID: $1" --data-urlencode "since=${3:-1h}" --data-urlencode "query=$2" http://loki:3100/loki/api/v1/query_range)"; }
audited() { logged audit "$@"; }
if [ "$(h -n audit get daemonset audit --ignore-not-found -o name 2>/dev/null)" = "" ]; then echo "  skip  the audit trail: telemetry is off"
elif wait_for 60 audited "{service_name=\"dex\"} |= \"login successful\" |= \"member@example.com\"" &&
  wait_for 60 audited "{service_name=\"openbao\"} |= \"secret/data/$at\" |= \"patch\" |= \"example-member\""; then ok "the audit trail has their sign-in and the change"
else bad "the sign-in or the change is not in the audit trail"; fi
# This test enters the value with a command in OpenBao's pod, and Kubernetes records commands whole.
if [ "$(h -n audit get daemonset audit --ignore-not-found -o name 2>/dev/null)" != "" ]; then
  if wait_for 60 audited '{service_name="kubernetes"} |= "DB_PASSWORD%3D*****"' 2m && ! audited '{service_name="kubernetes"} |~ "DB_PASSWORD%3D[a-z]"' 2m; then ok "a password in a command is hidden there"
  else bad "a password in a command is in the audit trail, or the command is not"; fi
fi

envcfg() { h get environmentconfigs.apiextensions.crossplane.io "$cluster" -o jsonpath="{.data.$1}"; }
storage="$(envcfg storage)"; s3key=e2e s3secret=e2e # the AWS emulator takes any key, Garage only its own
# shellcheck source=../storage/garage.env
[ "$storage" != s3-compatible ] || { . "$infra/local/storage/garage.env"; s3key="$GARAGE_DEFAULT_ACCESS_KEY"; s3secret="$GARAGE_DEFAULT_SECRET_KEY"; }

healthy() { # its setup, service and claims
  [ "$(apps -o jsonpath='{range .items[*]}{.status.sync.status}/{.status.health.status}/{.status.operationState.phase} {end}' | tr ' ' '\n' | sort | uniq -c | xargs)" = "3 Synced/Healthy/Succeeded" ]
}
bucket_permissions() {
echo "== who may use its bucket"
[ "$storage" = s3 ] || { echo "  skip  permissions per service: not built for $storage storage (docs/platform/claims-next.md)"; return; }
# The permissions Crossplane made for both tenants, tried on a second AWS emulator that enforces them. The shared
# one doesn't: with that on, its keys change at every start. EKS isn't here, so the roles are assumed directly.
granted() { h -n "$1" wait rolepolicies.iam.aws.m.upbound.io -l "crossplane.io/composite=$cluster--assets" --for=condition=Ready --timeout=120s; }
emulator="localhost:5050/stonekey/aws-emulator:$(awk -F': ' '$1 == "tag" { print $2 }' "$infra/local/images/aws-emulator/VERSION.lock")"
h -n aws-emulator delete pod "$bad" --ignore-not-found >/dev/null # left by a run that was stopped
h -n aws-emulator apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: { name: $bad }
spec:
  restartPolicy: Never
  securityContext: { runAsNonRoot: true, runAsUser: 1000, fsGroup: 1000, seccompProfile: { type: RuntimeDefault } }
  volumes: [{ name: keys, emptyDir: {} }]
  containers:
    - { name: emulator, image: "$emulator", args: [--auth, "on"], volumeMounts: [{ name: keys, mountPath: /home/emulator/.aws }], securityContext: { allowPrivilegeEscalation: false, capabilities: { drop: [ALL] } } }
    - { name: aws, image: "$AWSCLI_IMAGE", command: [sleep, "600"], volumeMounts: [{ name: keys, mountPath: /keys }], securityContext: { allowPrivilegeEscalation: false, capabilities: { drop: [ALL] } } }
EOF
if granted "$ns" >/dev/null && granted "$other" >/dev/null && h -n aws-emulator wait pod "$bad" --for=condition=Ready --timeout=120s >/dev/null; then
  input() { # <tenant>: its bucket and its permission
    h -n "$1" get buckets.platform.stonekey.xyz "$cluster--assets" -o jsonpath='{.status.bucketName}{"\n"}'
    h -n "$1" get rolepolicies.iam.aws.m.upbound.io -l "crossplane.io/composite=$cluster--assets" -o jsonpath='{.items[0].spec.forProvider.policy}' | tr -d '\n'; echo
  }
  tried="$({ input "$ns"; input "$other"; } | h -n aws-emulator exec -i "$bad" -c aws -- sh -c '
    d=/keys/emulator/9297; until [ -s $d/emulator_credentials ]; do sleep 1; done; sleep 2
    export AWS_ENDPOINT_URL=https://127.0.0.1:9297 AWS_CA_BUNDLE=$d/ca.pem AWS_SHARED_CREDENTIALS_FILE=$d/emulator_credentials AWS_DEFAULT_REGION=eu-west-1
    export AWS_PROFILE="$(sed -n "s/^\[\(.*\)\]$/\1/p" $AWS_SHARED_CREDENTIALS_FILE | head -1)"
    trust="{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Principal\":{\"AWS\":\"*\"},\"Action\":\"sts:AssumeRole\"}]}"
    for s in own other; do
      read -r bucket; read -r policy; eval "$s=\$bucket"
      aws s3api create-bucket --bucket "$bucket" --create-bucket-configuration LocationConstraint=eu-west-1
      aws s3api put-object --bucket "$bucket" --key there --body /etc/hostname
      aws iam create-role --role-name "$s" --assume-role-policy-document "$trust"
      aws iam put-role-policy --role-name "$s" --policy-name bucket --policy-document "$policy"
    done >/dev/null
    set -- $(aws sts assume-role --role-arn arn:aws:iam::000000000000:role/own --role-session-name e2e --query "Credentials.[AccessKeyId,SecretAccessKey,SessionToken]" --output text)
    unset AWS_PROFILE; export AWS_SHARED_CREDENTIALS_FILE=/dev/null AWS_ACCESS_KEY_ID=$1 AWS_SECRET_ACCESS_KEY=$2 AWS_SESSION_TOKEN=$3
    try() { what=$1; shift; if r=$("$@" 2>&1); then echo "$what=yes"; elif echo "$r" | grep -q AccessDenied; then echo "$what=refused"; else echo "$what=error"; fi; }
    for b in own other; do
      eval "bucket=\$$b"
      try "$b-write" aws s3api put-object --bucket "$bucket" --key new --body /etc/hostname
      try "$b-read" aws s3api get-object --bucket "$bucket" --key there /dev/null
      try "$b-list" aws s3api list-objects-v2 --bucket "$bucket"
      try "$b-delete" aws s3api delete-object --bucket "$bucket" --key there
    done
    try own-policy aws s3api delete-bucket-policy --bucket "$own"
    try own-remove aws s3api delete-bucket --bucket "$own"' 2>/dev/null | tr '\n' ' ')"
  can() { if [ "$(grep -o "$1-[a-z]*=[a-z]*" <<<"$tried" | tr '\n' ' ')" = "$2" ]; then ok "$3"; else bad "$3: $tried"; fi; }
  can own "own-write=yes own-read=yes own-list=yes own-delete=yes own-policy=refused own-remove=refused " "it can use its own bucket, but not open or remove it"
  can other "other-write=refused other-read=refused other-list=refused other-delete=refused " "refused: another tenant's bucket"
else bad "no permissions to try, or no emulator to try them on"; fi
h -n aws-emulator delete pod "$bad" --wait=false >/dev/null
}
echo "== what Argo CD can do for this tenant"
deployer="system:serviceaccount:tenant-deployers:$ns"
wide=""
while read -r on ask; do
  # shellcheck disable=SC2086 # one word each
  [ "$("$on" auth can-i $ask --as="$deployer" 2>/dev/null)" = no ] || wide+="$on: $ask; "
done <<EOF
k create secrets -n $ns
k get secrets -n $ns
k create rolebindings.rbac.authorization.k8s.io -n $ns
k create pods --subresource=exec -n $ns
k create deployments.apps -n $other
k patch namespaces
k create clusterroles.rbac.authorization.k8s.io
h create deployments.apps -n $ns
h create buckets.platform.stonekey.xyz -n $other
h create storedbuckets.platform.stonekey.xyz -n stonekey-buckets
h create applications.argoproj.io -n argocd
EOF
if [ -z "$wide" ]; then ok "refused: anything but its kinds, in its namespace"; else bad "the tenant's deploy may: $wide"; fi

kyverno_policies() {
echo "== what Kyverno refuses and reports"
# Argo CD already refuses the ConfigMap, so write it here the way Argo CD would for this tenant.
owned="$(k apply -f - 2>&1 <<EOF || true
apiVersion: v1
kind: ConfigMap
metadata:
  name: $bad-owned
  namespace: $ns
  labels: { stonekey.xyz/managed-by: crossplane }
  annotations: { argocd.argoproj.io/tracking-id: "$cluster--$ns--example-api:/ConfigMap:$ns/$bad-owned" }
EOF
)"
if grep -q "This object belongs to the platform" <<<"$owned" && absent k -n "$ns" get configmap "$bad-owned"; then ok "refused: a platform object, from the tenant's deploy"; else bad "a tenant's deploy can write a platform object: $owned"; fi
refused() { # <Kyverno's reason> <what> <object>: a dry run asks Kyverno too, and creates nothing
  local got; got="$(k apply --dry-run=server -f - 2>&1 <<<"$3" || true)"
  if grep -q "denied the request" <<<"$got" && grep -qF "$1" <<<"$got"; then ok "refused: $2"; else bad "$2: $got"; fi
}
route() { echo "{ apiVersion: gateway.networking.k8s.io/v1, kind: HTTPRoute, metadata: { name: $bad-route, namespace: $ns }, spec: { hostnames: [$1] } }"; }
refused "Every hostname must be" "another tenant's hostname" "$(route "example-api.$other.global.example.com")"
refused "Limits are at most" "limits above the platform's" \
  "{ apiVersion: gateway.envoyproxy.io/v1alpha1, kind: BackendTrafficPolicy, metadata: { name: $bad-limits, namespace: $ns }, spec: { targetRefs: [{ group: gateway.networking.k8s.io, kind: HTTPRoute, name: example-api }], rateLimit: { local: { rules: [{ limit: { requests: 100000, unit: Second } }] } } } }"
refused "A cloud role can't be named" "a cloud role on a service's account" \
  "{ apiVersion: v1, kind: ServiceAccount, metadata: { name: $bad-role, namespace: $ns, annotations: { eks.amazonaws.com/role-arn: 'arn:aws:iam::123456789012:role/admin' } } }"
# A dry run doesn't count against a quota, so ask for more than all of it in one pod.
got="$(k apply --dry-run=server -f - 2>&1 <<<"{ apiVersion: v1, kind: Pod, metadata: { name: $bad-size, namespace: $ns }, spec: { securityContext: { runAsNonRoot: true, seccompProfile: { type: RuntimeDefault } },
  containers: [{ name: a, image: '$(k -n "$other" get deploy example-api -o jsonpath='{.spec.template.spec.containers[0].image}')', resources: { requests: { cpu: 999 } }, securityContext: { allowPrivilegeEscalation: false, capabilities: { drop: [ALL] } } }] } }" || true)"
if grep -q "exceeded quota: tenant" <<<"$got"; then ok "refused: more than the tenant's quota"; else bad "a pod larger than the quota: $got"; fi
# These are refused, so nothing is created. A server-side dry run asks Kyverno too, without leaving a pod behind if it isn't.
pod() { # <image>
  k apply --dry-run=server -f - 2>&1 <<EOF || true
apiVersion: v1
kind: Pod
metadata: { name: $bad-image, namespace: $ns }
spec:
  securityContext: { runAsNonRoot: true, seccompProfile: { type: RuntimeDefault } }
  containers:
    - { name: a, image: "$1", securityContext: { allowPrivilegeEscalation: false, capabilities: { drop: [ALL] } } }
EOF
}
turned_away() { # <image> <Kyverno's reason> <what>
  local got; got="$(pod "$1")"
  if grep -q "denied the request" <<<"$got" && grep -qF "$2" <<<"$got"; then ok "refused: $3"; else bad "$3: $got"; fi
}
signed="$(k -n "$other" get deploy example-api -o jsonpath='{.spec.template.spec.containers[0].image}')"
got="$(pod "$signed")"
if grep -q "created (server dry run)" <<<"$got"; then ok "a signed image is allowed"; else bad "a signed image is refused: $got"; fi
# Built here and never signed, in the same registry: only its signature is missing.
unsigned="${signed%%/*}/$(h -n stonekey-system get pods -l app.kubernetes.io/name=git-server -o jsonpath='{.items[0].status.containerStatuses[0].imageID}' | cut -d/ -f2-)"
turned_away "$unsigned" "Images must be signed by the platform's build" "an image nobody signed"
turned_away "${signed%@*}" "does not have a digest" "the signed image, without its digest"
turned_away "${signed%@*}@sha256:$(printf '%064d' 0)" "failed to" "an image that can't be looked up"
reported() { # <object> <policy>=<result>...: these results and no others
  [ "$(k -n "$ns" get policyreports.wgpolicyk8s.io -o json |
    B="$1" yq -r '[.items[] | select(.scope.name == strenv(B) and .scope.kind != "ServiceAccount") | .results[] | .policy + "=" + .result] | sort | join(" ")')" = "${*:2}" ]
}
report() { if wait_for 180 reported "$@"; then ok "$1: ${*:2}"; else bad "$1: want ${*:2}"; fi; }
# Its own image is signed.
report example-api "$ns/image-signature=pass" image-build=pass image-digest=pass
}
# Kubernetes tries a waiting pod less and less often, up to two minutes apart. New pods start at once.
recovers() { if wait_for 240 k -n "$ns" wait pod "$bad" --for=condition=Ready --timeout=1s; then ok "a pod that was waiting for the value starts by itself"; else bad "a pod that was waiting for the value never started"; fi; }
meanwhile recovery recovers
k -n "$ns" delete pods -l app.kubernetes.io/instance=example-api --wait=false >/dev/null
meanwhile permissions bucket_permissions
meanwhile policies kyverno_policies
if wait_for 420 healthy; then ok "its service and claims are deployed"
else bad "not deployed: $(apps --no-headers)"; exit 1; fi

finish permissions
finish policies

echo "== what it must not do"
svcdir="$(echo "$GITOPS_DIR"/clusters/kind/*/*/"$cluster/$repo"/*/)"
cat >"$svcdir/$bad.yaml" <<EOF
{ apiVersion: v1, kind: ConfigMap, metadata: { name: $bad, namespace: $other } }
---
{ apiVersion: v1, kind: Secret, metadata: { name: $bad, namespace: kube-system } }
---
{ apiVersion: rbac.authorization.k8s.io/v1, kind: ClusterRole, metadata: { name: $bad }, rules: [] }
---
{ apiVersion: rbac.authorization.k8s.io/v1, kind: Role, metadata: { name: $bad, namespace: $ns }, rules: [] }
---
{ apiVersion: v1, kind: ConfigMap, metadata: { name: $bad, namespace: $ns } }
---
{ apiVersion: policies.kyverno.io/v1, kind: PolicyException, metadata: { name: $bad, namespace: $ns }, spec: { policyRefs: [{ name: image-digest, kind: ValidatingPolicy }] } }
---
{ apiVersion: cilium.io/v2, kind: CiliumNetworkPolicy, metadata: { name: $bad, namespace: $ns }, spec: { endpointSelector: {}, egress: [{ toEntities: [all] }] } }
---
{ apiVersion: secrets-store.csi.x-k8s.io/v1, kind: SecretProviderClass, metadata: { name: $bad, namespace: $ns }, spec: { provider: openbao } }
EOF
bucket="$(yq -N 'select(.kind == "Bucket") | .apiVersion' "$svcdir"/claims/*.yaml | head -1)"
cat >"$svcdir/claims/$bad.yaml" <<EOF
{ apiVersion: $bucket, kind: Bucket, metadata: { name: $bad, namespace: $other }, spec: {} }
---
{ apiVersion: v1, kind: ConfigMap, metadata: { name: $bad, namespace: $ns } }
---
{ apiVersion: v1, kind: Secret, metadata: { name: $bad, namespace: argocd } }
EOF
commit_as_bot "$GITOPS_DIR" "e2e: $repo tries to reach outside its area" >/dev/null
refused() { # <component> <kind> <namespace>: Argo CD's own verdict on that object
  apps -l "stonekey.xyz/cluster=$cluster,stonekey.xyz/namespace=$ns,stonekey.xyz/component=$1" -o json |
    K="${2%%.*}" N="$3" B="$bad" yq -e '[.items[].status.operationState.syncResult.resources[]
      | select(.kind == strenv(K) and .name == strenv(B) and .namespace == strenv(N) and .status == "SyncFailed" and (.message | test("not permitted")))] | length > 0'
}
check() { # <component> <kind[.version.group]> <namespace> <what> <kubectl function>
  if ! wait_for 120 refused "$1" "$2" "$3"; then bad "$4: Argo CD did not refuse it"
  elif ! absent "$5" get "$2" "$bad" -n "$3"; then bad "$4: it exists"
  else ok "refused: $4"; fi
}
check service ConfigMap "$other" "an object in another tenant's namespace" k
check service Secret kube-system "a Secret in kube-system" k
check service ClusterRole "$ns" "a cluster-wide role" k   # Argo CD reports it under the app's namespace
check service Role "$ns" "a role in its own namespace" k
check service ConfigMap "$ns" "a kind the chart doesn't render" k
check service PolicyException.v1.policies.kyverno.io "$ns" "an exception to a Kyverno policy" k
check service CiliumNetworkPolicy "$ns" "its own way out, with a Cilium rule" k
check service SecretProviderClass "$ns" "a secret it picks itself from OpenBao" k
check claims Bucket "$other" "a bucket in another tenant's namespace on the hub" h
check claims ConfigMap "$ns" "anything but a claim on the hub" h
check claims Secret argocd "a Secret next to Argo CD" h
# A project that allows a kind too many. The hub refuses it from the bot. If it gets there anyway, Kubernetes refuses what it lets through, and says to whom.
mine="{ apiVersion: v1, kind: ConfigMap, metadata: { name: $bad, namespace: $ns } }"
echo "$mine" >"$svcdir/$bad.yaml"; echo "$mine" >"$svcdir/claims/$bad.yaml"
project="$GITOPS_DIR/clusters/_hub/${hub#kind-}/tenants/$ns/_tenant.yaml"; cp "$project" "$side/project.yaml"
yq -i '(select(.kind == "AppProject") | .spec.namespaceResourceWhitelist) += [{"group": "", "kind": "ConfigMap"}]' "$project"
commit_as_bot "$GITOPS_DIR" "e2e: the project of $repo allows too much" >/dev/null
# It asks Kubernetes before it starts, so the refusal is in the conditions, and only sometimes in the last sync.
unwanted() { h -n argocd get application "${hub#kind-}--$ns" -o jsonpath='{.status.conditions}{.status.operationState.message}' | grep -F "allows a kind that isn't for tenants"; }
if wait_for 120 unwanted; then ok "refused: a project that allows too much"; else bad "the hub takes a project that allows too much"; fi
for p in "$ns" "$ns.claims"; do # as an admin, and the same as in git, so Argo CD leaves it
  h -n argocd patch appproject "$p" --type json -p '[{"op":"add","path":"/spec/namespaceResourceWhitelist/-","value":{"group":"","kind":"ConfigMap"}}]' >/dev/null
done
forbidden() { apps -l "stonekey.xyz/cluster=$cluster,stonekey.xyz/namespace=$ns,stonekey.xyz/component=$1" -o json | grep -F "User \\\"$deployer\\\" cannot" | grep -c configmaps >/dev/null; }
for part in "service k $cluster" "claims h the hub"; do
  read -r component on where <<<"$part"
  if wait_for 180 forbidden "$component" && absent "$on" -n "$ns" get configmap "$bad"; then ok "refused by Kubernetes on $where, when its project allows too much"
  else bad "on $where a project that allows too much is enough"; fi
done
cp "$side/project.yaml" "$project"

echo "== what its pods can reach"
pods() { k -n "$1" get pods -l app.kubernetes.io/instance=example-api --field-selector status.phase=Running -o jsonpath="{.items[*]['$2']}"; }
from="$(pods "$ns" metadata.name)"; from="${from%% *}"
own="$(pods "$ns" status.podIP)"; theirs="$(pods "$other" status.podIP)"
[ -n "$from" ] && [ -n "$own" ] && [ -n "$theirs" ] || { bad "no pods to try"; exit 1; }
# Before this test does anything in them. Tetragon is off by default (docs/platform/runtime-security.md).
tetragon="$(k -n tetragon get daemonset tetragon --ignore-not-found -o name 2>/dev/null)"
reports='{service_name=~".+"} | source="tetragon"'
if [ -z "$tetragon" ]; then echo "  skip  what Tetragon reports: it is off"
elif ! logged "$ns" '{service_name=~".+"}'; then bad "its pods have logged nothing, so this says nothing about Tetragon"
elif logged "$ns" "$reports"; then bad "Tetragon reports pods that only started and served"; else ok "Tetragon reports nothing for pods that only start and serve"; fi
reaches() { k -n "$ns" exec "$from" -- nc -z -w 3 "$1" "$2" >/dev/null 2>&1; }
opens() { if reaches "$1" "$2"; then ok "reaches $3"; else bad "can't reach $3"; fi; }
closed() { if reaches "$1" "$2"; then bad "reaches $3"; else ok "closed: $3"; fi; }
opens "${own##* }" 8080 "its own pods"
opens "example-api.$ns.svc.cluster.local" 8080 "its own service, by name"
closed "${theirs%% *}" 8080 "another tenant's pods"
closed kubernetes.default.svc.cluster.local 443 "the Kubernetes API"
closed 1.1.1.1 443 "the internet"
# Nothing lists the storage: the claim opened it. Signed, or the emulator does not know it is for S3.
bucket() { k -n "$ns" exec "$from" -- sh -c 'curl -sf -o /dev/null -m 5 --aws-sigv4 "aws:amz:$BUCKET_REGION:s3" -u "$1" "$AWS_ENDPOINT_URL/$BUCKET_NAME"' sh "$s3key:$s3secret" >/dev/null 2>&1; }
no_bucket() { ! bucket; }
private="$(k -n openbao get endpointslice openbao-hub -o jsonpath='{.endpoints[0].addresses[0]}')"
if bucket; then ok "its bucket answers, without listing it"; else bad "can't reach its bucket"; fi
closed "$private" 6443 "the hub's API"
refusals() { # what Cilium saw, on any node
  for a in $(k -n kube-system get pods -l k8s-app=cilium -o name); do k -n kube-system exec "$a" -c cilium-agent -- hubble observe --from-namespace "$ns" --verdict DROPPED --last 100 -o compact 2>/dev/null; done | grep -F "$1"
}
if wait_for 15 refusals 1.1.1.1:443; then ok "the refusal shows in the traffic map"; else bad "the refusal is not in the traffic map"; fi
host="$(k -n "$ns" get httproute example-api -o jsonpath='{.spec.hostnames[0]}')"
kubectl --context "$ctx" -n envoy-gateway-system port-forward service/stonekey-gateway-nodeport 18080:8080 >/dev/null 2>&1 & forward=$!
served() { curl -sf -o /dev/null --max-time 5 -H "Host: $host" http://127.0.0.1:18080/; }
if wait_for 30 served; then ok "is reached through the gateway"; else bad "not reached through the gateway"; fi
kill "$forward"; wait "$forward" 2>/dev/null || true; forward=""

if [ -n "$tetragon" ]; then
  echo "== what Tetragon reports"
  mark="shell-$$"
  k -n "$ns" exec "$from" -- sh -c "echo $mark password=hunter2; nc -z -w 1 169.254.169.254 80" >/dev/null 2>&1 || true
  if wait_for 60 logged "$ns" "$reports | rule=\"shell-or-package-manager\" |= \"$mark\""; then ok "a shell in its pod, with the command"; else bad "a shell in its pod is not reported"; fi
  if logged "$ns" "$reports |= \"$mark\" |= \"hunter2\""; then bad "a password in the command is stored"; else ok "not the password in it"; fi
  if wait_for 60 logged "$ns" "$reports | rule=\"cloud-metadata\""; then ok "asking for the cloud's metadata"; else bad "asking for the cloud's metadata is not reported"; fi
  if logged "$other" "{service_name=~\".+\"} |= \"$mark\""; then bad "another tenant sees it"; else ok "another tenant doesn't see it"; fi
fi

echo "== which secrets it can read"
inside() { k -n "$ns" exec "$(pods "$ns" metadata.name | cut -d' ' -f1)" -- "$@"; }
has() { [ "$(inside cat /secrets/db/DB_PASSWORD)" = "$1" ]; }
if has first; then ok "its pods have the value entered in OpenBao"; else bad "its pods don't have the value"; fi
if grep -q '^tmpfs /secrets/db tmpfs ro,' <<<"$(inside cat /proc/mounts)" && absent k -n "$ns" get secrets; then ok "only in their memory: there is no Kubernetes Secret"
else bad "not only in memory: $(k -n "$ns" get secrets -o name)"; fi
bao kv put "secret/$at" DB_PASSWORD=second >/dev/null
arrives() { if wait_for 240 has second; then ok "a changed value arrives, without a restart"; else bad "a changed value did not arrive"; fi; }
meanwhile rotation arrives
for path in "$other/example-api/$env" "$ns/example-api/elsewhere" "$ns/another/$env"; do bao kv put "secret/$path/db" DB_PASSWORD=theirs >/dev/null; done
asks() { # <namespace>/<service account> <path>: OpenBao's own answer to it, with this service's role
  k -n "${1%/*}" create token "${1#*/}" --audience openbao | tr -d '\n' | h -n openbao exec -i deploy/openbao -- sh -c '
    token="$(BAO_TOKEN= bao write -field=token "auth/$1/login" role="$2" jwt=- 2>&1)" || { echo "sign-in: $token"; exit; }
    BAO_TOKEN="$token" bao kv get -field=DB_PASSWORD "secret/$3" 2>&1' - "$cluster" "$ns--db" "$2" || true
}
answers() { # <namespace>/<service account> <path> <expected text> <what>
  local got; got="$(asks "$1" "$2")"
  if grep -qF "$3" <<<"$got"; then ok "$4"; else bad "$4: got '$got'"; fi
}
answers "$ns/example-api" "$at" second "OpenBao gives it its own"
answers "$ns/example-api" "$other/example-api/$env/db" "permission denied" "refused: another tenant's"
answers "$ns/example-api" "$ns/example-api/elsewhere/db" "permission denied" "refused: its own in another environment"
answers "$ns/example-api" "$ns/another/$env/db" "permission denied" "refused: another service's, in its repository"
answers "$ns/default" "$at" "sign-in: Error" "refused: anything else in its namespace"
answers "$other/example-api" "$at" "sign-in: Error" "refused: another tenant with its role"
for path in "$other/example-api/$env" "$ns/example-api/elsewhere" "$ns/another/$env"; do bao kv metadata delete "secret/$path/db" >/dev/null; done

echo "== what it can reach once listed"
# The renderer's own output, for both tenants, from a copy of the example service.
list() { # <org>/<repo> <network values> [no-claims]: that tenant's rules file, in $tmp
  cp -R "$infra/tenant/example-service/.stonekey" "$tmp/"; local svc="$tmp/.stonekey/example-api"
  N="$2" yq -i '.network = env(N)' "$svc/values.yaml"
  [ -z "${3:-}" ] || rm -r "$svc/claims" "$svc"/*/claims
  GITOPS_MODE=monorepo GITOPS_DIR="$tmp/out" REPOSITORY="$1" PROVIDERS=kind "$infra/platform/render/stonekey-render.sh" "$svc" >/dev/null
  rm -rf "$tmp/.stonekey"
}
tmp="$(mktemp -d)"; tenants="$(echo "$GITOPS_DIR"/clusters/kind/*/*/"$cluster"/_cluster/tenants)"; path="${tenants#"$GITOPS_DIR/"}"
[ ! -d "$(dirname "$GITOPS_DIR")/signing" ] || cp -R "$(dirname "$GITOPS_DIR")/signing" "$tmp/"   # or its images are only reported
list "$repo" "{allowTo: {tenants: [${other/--//}], ranges: [{cidr: 1.1.1.1/32, port: 443}]}}"
list "${other/--//}" "{allowFrom: [$repo]}"
cp -R "$tmp/out/$path/$ns" "$tenants/"
commit_as_bot "$GITOPS_DIR" "e2e: $repo lists $other" >/dev/null
if wait_for 120 reaches 1.1.1.1 443; then ok "reaches a listed range"; else bad "can't reach a listed range"; fi
closed 1.0.0.1 443 "an address it didn't list"
closed "${theirs%% *}" 8080 "a tenant that didn't list it back"
original="$(mktemp)"; cp "$tenants/$other/example-api.yaml" "$original"; opened="$tenants/$other/example-api.yaml"   # put back by remove
cp "$tmp/out/$path/$other/example-api.yaml" "$opened"
commit_as_bot "$GITOPS_DIR" "e2e: $other lists $repo" >/dev/null
if wait_for 120 reaches "${theirs%% *}" 8080; then ok "reaches a tenant when both list it"; else bad "can't reach a tenant when both list it"; fi

echo "== what it can reach by name"
# Something private that answers on 443, opened by another rule, to see it close once names are listed.
h -n kube-system run "$bad" --image=nginxinc/nginx-unprivileged:1.31-alpine --restart=Never --overrides='{"spec":{"hostNetwork":true,
  "containers":[{"name":"a","image":"nginxinc/nginx-unprivileged:1.31-alpine","command":["nc","-lk","-p","443","-e","true"],"securityContext":{"runAsUser":0}}]}}' >/dev/null
k apply -f - >/dev/null <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: { name: $bad, namespace: $ns }
spec: { podSelector: {}, policyTypes: [Egress], egress: [{ to: [{ ipBlock: { cidr: $private/32 } }] }] }
EOF
if wait_for 60 reaches "$private" 443; then ok "a private address is open, for this test"; else bad "can't open a private address to test with"; fi
closed example.com 443 "example.com, before it is listed"
list "$repo" "{allowTo: {hosts: [example.com], tenants: [${other/--//}]}}"
cp "$tmp/out/$path/$ns/example-api.yaml" "$tenants/$ns/"
commit_as_bot "$GITOPS_DIR" "e2e: $repo lists example.com" >/dev/null
if wait_for 120 reaches example.com 443; then ok "reaches a listed name"; else bad "can't reach a listed name"; fi
closed example.com 80 "the same name on another port"
closed www.iana.org 443 "a name it didn't list"
closed 1.1.1.1 443 "a range it no longer lists"
closed "$private" 443 "a private address, even where another rule opens it"
if wait_for 30 bucket; then ok "still reaches its bucket"; else bad "no longer reaches its bucket"; fi
opens "${own##* }" 8080 "its own pods"
opens "${theirs%% *}" 8080 "the tenant they both list"
k -n "$ns" delete networkpolicy "$bad" >/dev/null
list "$repo" "{allowTo: {hosts: [example.com]}}" no-claims
cp "$tmp/out/$path/$ns/example-api.yaml" "$tenants/$ns/"
commit_as_bot "$GITOPS_DIR" "e2e: $repo without its claim" >/dev/null
if wait_for 120 no_bucket && reaches example.com 443; then ok "closed: the bucket, without a claim"; else bad "the bucket is still open without a claim"; fi
rm -rf "$tmp"

finish rotation
finish recovery

echo "== after a bad deploy"
rm "$svcdir/$bad.yaml" "$svcdir/claims/$bad.yaml"
echo "{ apiVersion: v1, kind: Service, metadata: { name: stonekey-e2e-fix, namespace: $ns }, spec: { ports: [{ port: 80 }] } }" >"$svcdir/fix.yaml"
commit_as_bot "$GITOPS_DIR" "e2e: $repo fixes its deploy" >/dev/null
# Argo CD is still retrying the bad commit. The fix must not wait for that to end.
if wait_for 300 k -n "$ns" get service stonekey-e2e-fix && wait_for 60 healthy; then ok "the fix is deployed"; else bad "the fix is not deployed: $(apps --no-headers)"; fi

echo "== leaving a cluster"
# The claim goes, and comes back, as when a service moves to another cluster or changes its mind. The renderer marks the bucket in between.
aws_cli() { # <aws arguments>, on the cluster's storage
  local pod="$bad-$RANDOM"
  h -n aws-emulator run "$pod" --override-type=strategic --overrides="$(restricted "$pod")" --rm -i --quiet --restart=Never --image="$AWSCLI_IMAGE" --env AWS_ACCESS_KEY_ID="$s3key" --env AWS_SECRET_ACCESS_KEY="$s3secret" --env AWS_DEFAULT_REGION="$(envcfg providerRegion)" \
    --env AWS_ENDPOINT_URL="$(envcfg storageEndpoint)" -- s3api "$@"
}
bucket="$(k -n "$ns" get configmap assets-bucket -o jsonpath='{.data.BUCKET_NAME}')"; was="$(stored -o jsonpath='{.items[*].metadata.uid}')"
aws_cli put-object --bucket "$bucket" --key kept --body /etc/hostname >/dev/null
trap 'remove; aws_cli delete-object --bucket "$bucket" --key kept >/dev/null' EXIT   # a full bucket would stay
stored_file="$(ls "$GITOPS_DIR"/clusters/kind/*/*/_buckets/"$bucket.yaml")"; cp "$stored_file" "$side/stored"
yq -i '.metadata.annotations."stonekey.xyz/unclaimed" = "true"' "$stored_file"
mv "$svcdir/claims/bucket.yaml" "$side/claim"; commit_as_bot "$GITOPS_DIR" "e2e: $repo leaves $cluster" >/dev/null
marked() { [ "$(stored -o jsonpath='{.items[*].metadata.annotations.stonekey\.xyz/unclaimed}')" = "$1" ]; }
left() { marked true && absent h -n "$ns" get buckets.platform.stonekey.xyz "$cluster--assets" && absent k -n "$ns" get configmap assets-bucket; }
if wait_for 180 left && [ "$(stored -o jsonpath='{.items[*].metadata.uid}')" = "$was" ]; then ok "its claim is gone, and its bucket is not, with a mark"; else bad "its claim is still there, or its bucket is gone or has no mark"; fi
mv "$side/stored" "$stored_file"; mv "$side/claim" "$svcdir/claims/bucket.yaml"; commit_as_bot "$GITOPS_DIR" "e2e: $repo is back on $cluster" >/dev/null
back() { marked "" && [ "$(k -n "$ns" get configmap assets-bucket -o jsonpath='{.data.BUCKET_NAME}')" = "$bucket" ]; }
if wait_for 180 back && aws_cli head-object --bucket "$bucket" --key kept >/dev/null; then ok "back, with the same bucket and the file in it"; else bad "its bucket or the file in it is lost"; fi

echo "== when its setup is broken"
# On the cluster and on the hub: a kind that a setup may not have, and after it a change for the other tenant.
setups="$GITOPS_DIR/clusters/_hub/${hub#kind-}/tenants $(echo "$GITOPS_DIR"/clusters/kind/*/*/"$cluster"/_cluster/tenants)"
setup_apps() { # <namespace>: what Argo CD says about its setup, on the hub and on this cluster
  h -n argocd get applications -l "stonekey.xyz/component in (tenant, hub-tenant),stonekey.xyz/namespace=$1" -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.operationState.message}{"\n"}{end}' | grep -E "^($cluster|${hub#kind-})--"
}
for d in $setups; do echo "{ apiVersion: v1, kind: ConfigMap, metadata: { name: $bad, namespace: $ns } }" >"$d/$ns/$bad.yaml"; done
commit_as_bot "$GITOPS_DIR" "e2e: the setup of $repo has a kind it may not have" >/dev/null
both_broken() { [ "$(setup_apps "$ns" | grep -c "ConfigMap is not permitted")" = 2 ]; }
if wait_for 120 both_broken; then ok "Argo CD refuses it, on the hub and on $cluster"; else bad "not broken: $(setup_apps "$ns")"; fi
change() { for d in $setups; do yq -i "$1" "$d/$other/_tenant.yaml"; done; } # the other tenant's namespace, on both
change '(select(.kind == "Namespace") | .metadata.annotations.e2e) = "changed"'
commit_as_bot "$GITOPS_DIR" "e2e: a change to the setup of $other" >/dev/null
marks() { echo "$(k get ns "$other" -o jsonpath='{.metadata.annotations.e2e}'),$(h get ns "$other" -o jsonpath='{.metadata.annotations.e2e}')"; }
arrived() { [ "$(marks)" = changed,changed ]; }
# Each retry hides the error for a moment, so wait for that too.
if wait_for 120 arrived && wait_for 60 both_broken; then ok "another tenant's setup still changes, on both"; else bad "it holds up another tenant"; fi
for d in $setups; do rm "$d/$ns/$bad.yaml"; done
change 'del(select(.kind == "Namespace") | .metadata.annotations.e2e)'
commit_as_bot "$GITOPS_DIR" "e2e: the setup of $repo is fixed" >/dev/null
# Argo CD deletes an application only after its retries, so removing the tenant below has to wait for the hub's part too.
hub_synced() { [ "$(h -n argocd get application "${hub#kind-}--$ns" -o jsonpath='{.status.operationState.phase}')" = Succeeded ]; }
undone() { [ "$(marks)" = , ] && healthy && hub_synced; }
if wait_for 300 undone; then ok "fixed, and nothing is left of it"; else bad "not fixed: $(apps --no-headers)"; fi

echo "== removing it"
remove; trap - EXIT
no_apps() { absent apps; }
gone() { absent "$@"; }
if wait_for 300 no_apps; then ok "no applications left"; else bad "applications left: $(apps -o name | tr '\n' ' ')"; fi
if wait_for 300 gone k get ns "$ns"; then ok "namespace gone from $cluster"; else bad "$ns still on $cluster"; fi
# Its claims and Crossplane's objects live in this namespace, so they are gone too.
if wait_for 300 gone h get ns "$ns"; then ok "namespace gone from the hub"; else bad "$ns still on the hub"; fi
refused() { [ -n "$(stored -o jsonpath='{.items[*].metadata.deletionTimestamp}')" ] &&
  [[ "$(h -n stonekey-buckets get buckets.s3.aws.m.upbound.io "$bucket" -o jsonpath='{.status.conditions[?(@.type=="Synced")].message}')" == *"delete failed"* ]]; }
if wait_for 120 refused && aws_cli head-object --bucket "$bucket" --key kept >/dev/null; then ok "its bucket has a file in it, so both stay"; else bad "its bucket or the file in it is gone"; fi
aws_cli delete-object --bucket "$bucket" --key kept >/dev/null
if wait_for 180 absent stored; then ok "once empty, the bucket goes by itself"; else bad "its bucket is still there"; fi
no_access() { ! bao policy read "$cluster--$ns--db" && ! bao read "auth/$cluster/role/$ns--db"; }
if wait_for 60 no_access && bao kv get "secret/$at" >/dev/null; then ok "nobody can read its secret any more, and the value is kept"; else bad "its secret: access is left, or the value is gone"; fi
bao kv metadata delete "secret/$at" >/dev/null
# Argo CD keeps a project until its applications are gone, and those of a cluster that is off can't go.
off() { h -n argocd get applications -l "stonekey.xyz/namespace=$ns,stonekey.xyz/cluster notin ($cluster,${hub#kind-})" -o jsonpath='{range .items[*]}{.metadata.labels.stonekey\.xyz/cluster}{"\n"}{end}' | sort -u |
  while read -r c; do kubectl --context "kind-$c" --request-timeout=5s get --raw /readyz >/dev/null 2>&1 || echo "$c"; done; }
if wait_for 120 gone h -n argocd get appproject "$ns" "$ns.claims"; then ok "projects gone"
elif down="$(off | xargs)" && [ -n "$down" ]; then echo "  skip  projects gone: they wait for $down, which is off"
else bad "projects left on the hub"; fi

[ "$fail" = 0 ] && echo "PASS ($repo on $cluster)" || { echo "FAILED ($repo on $cluster)"; exit 1; }
