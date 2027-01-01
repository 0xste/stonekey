#!/usr/bin/env bats
# Renderer contract tests (platform/render/stonekey-render.sh): placement (SK-5, docs/platform/geo.md), overlays, claims,
# tenancy generation, platform identity, and the bot-only GitOps repo.
# Uses a fixture chart that echoes values, so it tests the renderer and not the chart.
#   mise exec -- bats platform/render/tests

load fixtures/service

setup() { service; }

@test "global is the default: every env region, every provider" {
  render
  [ "$status" -eq 0 ]
  for c in eks/development/eu-west/eks-dev eks/production/us-east/eks-us eks/production/eu-central/eks-eu \
           kind/development/eu-west/loc-dev kind/production/us-east/loc-us kind/production/eu-central/loc-eu; do
    [ -f "$(out "$c")/workload.yaml" ]
  done
  [ "$(val kind/production/us-east/loc-us placementMode)" = global ]
  [ "$(val kind/production/us-east/loc-us regions)" = "us-east,eu-central" ]
}

@test "RENDER_INFO is YAML a program can read, whatever a tenant writes in it" {
  envdir production $'placement:\n  regions: [eu-central]\n  regionalUnlock: "law: \\"EU\\"\\nservice: other"'
  SOURCE_SHA=12e4567 render; [ "$status" -eq 0 ]
  i="$(out kind/production/eu-central/loc-eu)/RENDER_INFO"
  [ "$(yq '[.service, .source.commit, .cluster.name, .cluster.environment, .placement.regions[0], .chart.name] | join(" ")' "$i")" = "$(yq .metadata.name "$T"/svc/catalog-info.yaml) 12e4567 loc-eu production eu-central workload" ]
  [ "$(yq .placement.regionalUnlock "$i")" = $'law: "EU"\nservice: other' ]
  grep -qx '  commit: "12e4567"' "$i"
  # Paths as the service's repository has them, not as this machine does.
  yq '.values[]' "$i" | grep -qx 'deploy/env/production/values.yaml'
  [ "$(yq '.values[-1]' "$i")" = "platform identity" ]
}

@test "target overlay comes from the cluster, not the tenant" {
  render
  [ "$(val eks/production/us-east/eks-us target)" = eks ]
  [ "$(val kind/production/us-east/loc-us target)" = local ]
}

@test "a target with no overlay file fails (kind is a provider, not a target)" {
  sed -i.bak 's/cluster: loc-us,   target: local,/cluster: loc-us,   target: kind, /' "$INVENTORY"
  render
  [ "$status" -ne 0 ]
  [[ "$output" == *"target 'kind'"*"not found"* ]] || false
}

@test "regional placement without an unlock fails and writes nothing" {
  envdir production 'placement: { regions: [eu-central] }'
  render
  [ "$status" -ne 0 ]
  [[ "$output" == *"needs placement.regionalUnlock"* ]] || false
  [ ! -d "$GITOPS_DIR/clusters" ]
}

@test "regional placement with an unlock deploys only there and records the reason" {
  envdir production $'placement:\n  regions: [eu-central]\n  regionalUnlock: "EU data residency (JIRA-1)"'
  render
  [ "$status" -eq 0 ]
  [ -f "$(out kind/production/eu-central/loc-eu)/workload.yaml" ]
  [ ! -d "$(out kind/production/us-east/loc-us)" ]
  [ "$(val kind/production/eu-central/loc-eu placementMode)" = regional ]
  [ "$(val kind/production/eu-central/loc-eu regionalUnlock)" = "EU data residency (JIRA-1)" ]
  [ "$(yq .placement.regionalUnlock "$(out kind/production/eu-central/loc-eu)/RENDER_INFO")" = "EU data residency (JIRA-1)" ]
  [ -f "$(out kind/development/eu-west/loc-dev)/workload.yaml" ]   # other envs stay global
}

@test "unknown region fails" {
  envdir production $'placement:\n  regions: [ap-south-1]\n  regionalUnlock: "x"'
  render
  [ "$status" -ne 0 ]; [[ "$output" == *"not in the registry"* ]] || false
}

@test "mixing global with explicit regions fails" {
  envdir production $'placement:\n  regions: [global, us-east]\n  regionalUnlock: "x"'
  render
  [ "$status" -ne 0 ]; [[ "$output" == *"mixes 'global'"* ]] || false
}

@test "unknown environment folder fails" {
  envdir staging 'logLevel: debug'
  render
  [ "$status" -ne 0 ]; [[ "$output" == *"unknown environment"* ]] || false
}

@test "region folder for an unplaced region fails" {
  envdir production $'placement:\n  regions: [eu-central]\n  regionalUnlock: "x"'
  mkdir -p "$SVC/deploy/env/production/us-east"; printf 'logLevel: debug\n' >"$SVC/deploy/env/production/us-east/values.yaml"
  render
  [ "$status" -ne 0 ]; [[ "$output" == *"isn't placed in"* ]] || false
}

@test "placement can't be set in region values" {
  mkdir -p "$SVC/deploy/env/production/us-east"
  printf 'placement: { regions: [us-east] }\n' >"$SVC/deploy/env/production/us-east/values.yaml"
  render
  [ "$status" -ne 0 ]; [[ "$output" == *"placement can only be set in base or env"* ]] || false
}

@test "values precedence: base < env < env/region" {
  envdir production 'logLevel: warn'
  mkdir -p "$SVC/deploy/env/production/us-east"; printf 'logLevel: error\n' >"$SVC/deploy/env/production/us-east/values.yaml"
  render
  [ "$(val kind/development/eu-west/loc-dev logLevel)" = info ]
  [ "$(val kind/production/eu-central/loc-eu logLevel)" = warn ]
  [ "$(val kind/production/us-east/loc-us logLevel)" = error ]
}

@test "tenants can't spoof platform identity" {
  printf 'global: { env: production, region: evil-1, regions: [evil-1] }\nfullnameOverride: other-svc\n' >>"$SVC/deploy/base/values.yaml"
  render
  [ "$(val kind/development/eu-west/loc-dev env)" = development ]
  [ "$(val kind/development/eu-west/loc-dev region)" = eu-west ]
  # Object names (and so hostnames) are pinned to the catalog name.
  [ "$(val kind/development/eu-west/loc-dev fullname)" = "$(yq .metadata.name "$SVC/catalog-info.yaml")" ]
}

@test "claims: env replaces base by filename; hub name, namespace, labels and wave are injected" {
  mkdir -p "$SVC/deploy/env/production/claims"
  printf 'apiVersion: platform.stonekey.xyz/v1alpha1\nkind: Bucket\nmetadata: { name: assets, namespace: wrong }\nspec: { lifecycle: { retentionDays: 7 } }\n' \
    >"$SVC/deploy/env/production/claims/bucket.yaml"
  render
  [ "$status" -eq 0 ]
  b="$(out kind/production/us-east/loc-us)/claims/bucket.yaml"
  [ ! -e "$(out kind/production/us-east/loc-us)/bucket.yaml" ]   # claims never sit next to the workload
  [ "$(yq .spec.lifecycle.retentionDays "$b")" = 7 ]
  [ "$(yq .metadata.name "$b")" = loc-us--assets ]
  [ "$(yq .metadata.namespace "$b")" = team--a ]
  [ "$(yq '.metadata.labels."stonekey.xyz/logical-name"' "$b")" = assets ]
  [ "$(yq '.metadata.labels."stonekey.xyz/cluster"' "$b")" = loc-us ]
  [ "$(yq '.metadata.labels."stonekey.xyz/tenant"' "$b")" = team--a ]
  [ "$(yq '.metadata.annotations."argocd.argoproj.io/sync-wave"' "$b")" = "-1" ]
  [ "$(yq .spec.lifecycle.retentionDays "$(out kind/development/eu-west/loc-dev)/claims/bucket.yaml")" = 30 ]
  # Same logical name on two clusters -> two distinct hub XRs in the same namespace.
  [ "$(yq .metadata.name "$(out kind/production/eu-central/loc-eu)/claims/bucket.yaml")" = loc-eu--assets ]
}

@test "inventory: a Google cluster names its project, and environments don't share one" {
  gcs() { sed -i.bak "/cluster: $1/s/storage: s3 /storage: gcs$2 /" "$INVENTORY"; }
  gcs eks-dev ""
  render; [ "$status" -ne 0 ]; grep -q 'cluster eks-dev needs project: { id, number }' <<<"$output"
  sed -i.bak '/cluster: eks-dev/s/storage: gcs /storage: gcs, project: { id: one, number: "1" } /' "$INVENTORY"
  render; [ "$status" -eq 0 ]
  gcs eks-us ', project: { id: one, number: "1" }'
  render; [ "$status" -ne 0 ]; grep -q "project one is used by more than one environment" <<<"$output"
}

@test "identity: a service with a bucket on S3 gets one role, on EKS tied to its own ServiceAccount" {
  render; [ "$status" -eq 0 ]
  role() { echo "$GITOPS_DIR/clusters/_hub/$1/tenants/team--a/api/production/$2.yaml"; }
  f="$(role hub eks-us)"
  [ "$(yq -N '.kind + " " + .metadata.namespace + "/" + .metadata.name' "$f")" = "Role team--a/eks-us--api
PodIdentityAssociation team--a/eks-us--api" ]
  link="$(yq -N -o=json -I=0 'select(.kind == "PodIdentityAssociation") | .spec.forProvider' "$f")"
  [ "$link" = '{"region":"us-east-1","clusterName":"eks-us","namespace":"team--a","serviceAccount":"api","roleArnRef":{"name":"eks-us--api"}}' ]
  [ "$(yq 'select(.kind == "Role") | .spec.forProvider.assumeRolePolicy' "$f" | yq -p=json '.Statement[0].Principal.Service')" = pods.eks.amazonaws.com ]
  # Role names are global in an account: different for every cluster, at most 64 characters.
  names="$(yq -N 'select(.kind == "Role") | .metadata.annotations."crossplane.io/external-name"' "$GITOPS_DIR"/clusters/_hub/*/tenants/team--a/api/*/*.yaml | grep -v '^---$')"
  [ "$(wc -l <<<"$names")" -eq 5 ]; [ -z "$(sort <<<"$names" | uniq -d)" ]; ! grep -qE '^.{65,}$' <<<"$names" || false
  [ "$(yq -N '.kind' "$(role loc-mgmt loc-us)")" = Role ]   # no EKS to tie it to
  [ ! -e "$(role loc-mgmt loc-eu)" ]                        # not S3
  rm -r "$SVC/deploy/base/claims"; render; [ "$status" -eq 0 ]
  [ -z "$(find "$GITOPS_DIR"/clusters/_hub/*/tenants/team--a -type f ! -name _tenant.yaml)" ]
}

@test "identity: a service runs as its own ServiceAccount, whatever its values say" {
  printf 'image: { name: api, tag: v1 }\nserviceAccount: { create: false, name: other-svc }\n' >"$SVC/deploy/base/values.yaml"
  CHART_DIR="$INFRA/charts/workload" TARGETS_DIR="$INFRA/platform/targets" PROVIDERS=kind render
  [ "$status" -eq 0 ]
  w="$(out kind/development/eu-west/loc-dev)/workload.yaml"
  [ "$(yq -N 'select(.kind == "Deployment") | .spec.template.spec.serviceAccountName' "$w")" = api ]
  [ "$(yq -N 'select(.kind == "ServiceAccount") | .metadata.name' "$w")" = api ]
}

@test "claims: tenants can't spoof the cluster, logical-name, tenant or service labels" {
  printf 'apiVersion: platform.stonekey.xyz/v1alpha1\nkind: Bucket\nmetadata:\n  name: assets\n  labels:\n    stonekey.xyz/cluster: loc-eu\n    stonekey.xyz/logical-name: someone-elses\n    stonekey.xyz/tenant: team--b\n    stonekey.xyz/service: other-svc\n    app: mine\nspec: {}\n' \
    >"$SVC/deploy/base/claims/bucket.yaml"
  render
  [ "$status" -eq 0 ]
  b="$(out kind/production/us-east/loc-us)/claims/bucket.yaml"
  [ "$(yq '.metadata.labels."stonekey.xyz/cluster"' "$b")" = loc-us ]
  [ "$(yq '.metadata.labels."stonekey.xyz/logical-name"' "$b")" = assets ]
  [ "$(yq '.metadata.labels."stonekey.xyz/tenant"' "$b")" = team--a ]
  [ "$(yq '.metadata.labels."stonekey.xyz/service"' "$b")" = api ]
  [ "$(yq '.metadata.labels | has("app")' "$b")" = false ]
}

@test "claims: only the name and spec reach the hub" {
  # Any of these would let a tenant steer Argo CD or Crossplane, or block a deletion.
  cat >"$SVC/deploy/base/claims/bucket.yaml" <<'EOF'
apiVersion: platform.stonekey.xyz/v1alpha1
kind: Bucket
metadata:
  name: assets
  finalizers: [tenant/blocks-delete]
  ownerReferences: [{ apiVersion: v1, kind: Namespace, name: x, uid: y }]
  annotations:
    crossplane.io/paused: "true"
    argocd.argoproj.io/sync-options: Prune=false,Replace=true
spec: { lifecycle: { retentionDays: 30 } }
status: { bucketName: someone-elses }
EOF
  render
  [ "$status" -eq 0 ]
  b="$(out kind/production/us-east/loc-us)/claims/bucket.yaml"
  [ "$(yq 'keys | sort | join(",")' "$b")" = apiVersion,kind,metadata,spec ]
  [ "$(yq '.metadata | keys | sort | join(",")' "$b")" = annotations,labels,name,namespace ]
  [ "$(yq '.metadata.annotations | keys | join(",")' "$b")" = argocd.argoproj.io/sync-wave ]
  [ "$(yq '.spec.lifecycle.retentionDays' "$b")" = 30 ]
}

@test "claims: a hub name over 63 characters fails before anything is written" {
  printf 'apiVersion: platform.stonekey.xyz/v1alpha1\nkind: Bucket\nmetadata: { name: %s }\nspec: {}\n' "$(printf 'x%.0s' $(seq 1 60))" \
    >"$SVC/deploy/base/claims/long.yaml"
  render
  [ "$status" -ne 0 ]; [[ "$output" == *"max 63"* ]] || false
  [ ! -d "$GITOPS_DIR/clusters" ]
}

@test "claims: a missing or invalid name fails before anything is written" {
  for n in '""' -x x- Assets a_b a/b a..b; do
    printf 'apiVersion: platform.stonekey.xyz/v1alpha1\nkind: Bucket\nmetadata: { name: %s }\nspec: {}\n' "$n" >"$SVC/deploy/base/claims/x.yaml"
    render
    [ "$status" -ne 0 ] || { echo "accepted $n"; return 1; }
    [[ "$output" == *"x.yaml: claim name"* ]] || { echo "$output"; return 1; }
    [ ! -d "$GITOPS_DIR/clusters" ]
  done
}

@test "claims: two claims with one name fail before anything is written" {
  cp "$SVC/deploy/base/claims/bucket.yaml" "$SVC/deploy/base/claims/copy.yaml"
  render
  [ "$status" -ne 0 ]; [[ "$output" == *"more than one claim is named: Bucket assets"* ]] || false
  [ ! -d "$GITOPS_DIR/clusters" ]
}

@test "claims: two services in one repository can't use the same claim name" {
  render; [ "$status" -eq 0 ]
  render; [ "$status" -eq 0 ] # its own claims don't count
  before="$(git -C "$GITOPS_DIR" rev-parse HEAD)"
  yq -i '.metadata.name = "worker"' "$SVC/catalog-info.yaml"
  render
  [ "$status" -ne 0 ]; [[ "$output" == *"Bucket assets already belongs to service api"* ]] || false
  [ "$(git -C "$GITOPS_DIR" rev-parse HEAD)" = "$before" ]
  yq -i '.metadata.name = "jobs"' "$SVC/deploy/base/claims/bucket.yaml"
  render; [ "$status" -eq 0 ]
}

@test "claims: only the platform's claim APIs are accepted" {
  while IFS='|' read -r api kind; do
    printf 'apiVersion: %s\nkind: %s\nmetadata: { name: x }\nspec: {}\n' "$api" "$kind" >"$SVC/deploy/base/claims/x.yaml"
    render
    [ "$status" -ne 0 ]; [[ "$output" == *"x.yaml: '$api $kind' is not a claim"* ]] || false
    [ ! -d "$GITOPS_DIR/clusters" ]
  done <<'EOF'
kubernetes.m.crossplane.io/v1alpha1|Object
s3.aws.m.upbound.io/v1beta1|Bucket
v1|Secret
platform.stonekey.xyz/v9|Bucket
EOF
}

@test "claims: a second document in a claim file is checked too" {
  printf -- '---\napiVersion: v1\nkind: Pod\nmetadata: { name: x }\n' >>"$SVC/deploy/base/claims/bucket.yaml"
  render
  [ "$status" -ne 0 ]; [[ "$output" == *"'v1 Pod' is not a claim"* ]] || false
}

@test "claims: a symlink is rejected" {
  ln -s "$SVC/deploy/base/claims/bucket.yaml" "$SVC/deploy/base/claims/link.yaml"
  render
  [ "$status" -ne 0 ]; [[ "$output" == *"link.yaml: must be a regular file"* ]] || false
}

@test "claims: tenants can't choose the composition or adopt resources" {
  printf 'apiVersion: platform.stonekey.xyz/v1alpha1\nkind: Bucket\nmetadata: { name: assets }\nspec: { crossplane: { compositionRef: { name: bucket-gcs }, resourceRefs: [{ name: theirs }] } }\n' \
    >"$SVC/deploy/base/claims/bucket.yaml"
  render
  [ "$status" -eq 0 ]
  [ "$(yq .spec.crossplane "$(out kind/production/us-east/loc-us)/claims/bucket.yaml")" = null ]
  [ "$(yq -o=json -I=0 '.spec.crossplane' "$GITOPS_DIR"/clusters/kind/production/us-east/_buckets/*.yaml)" = '{"compositionSelector":{"matchLabels":{"stonekey.xyz/storage":"s3"}}}' ]
}

@test "claims: a secret goes to the hub like a bucket, but the same way for every storage" {
  printf 'apiVersion: platform.stonekey.xyz/v1alpha1\nkind: Secret\nmetadata: { name: assets }\nspec: { keys: [DB_PASSWORD], crossplane: { compositionRef: { name: theirs } } }\n' \
    >"$SVC/deploy/base/claims/secret.yaml"
  render
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  s="$(out kind/production/us-east/loc-us)/claims/secret.yaml"
  [ "$(yq '.metadata.namespace + "/" + .metadata.name' "$s")" = team--a/loc-us--assets ]
  [ "$(yq '.metadata.labels."stonekey.xyz/cluster" + " " + .metadata.labels."stonekey.xyz/logical-name"' "$s")" = "loc-us assets" ]
  [ "$(yq -o=json -I=0 '.spec' "$s")" = '{"keys":["DB_PASSWORD"]}' ]
}

@test "claims: a service gets its own secrets as files, and can't ask for another's" {
  printf 'apiVersion: platform.stonekey.xyz/v1alpha1\nkind: Secret\nmetadata: { name: db }\nspec: { keys: [DB_PASSWORD] }\n' >"$SVC/deploy/base/claims/secret.yaml"
  printf 'image: { name: api, tag: v1 }\nglobal: { secrets: [theirs] }\n' >"$SVC/deploy/base/values.yaml"
  CHART_DIR="$INFRA/charts/workload" TARGETS_DIR="$INFRA/platform/targets" PROVIDERS=kind render
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  w="$(out kind/development/eu-west/loc-dev)/workload.yaml"
  [ "$(yq -N 'select(.kind == "Deployment") | .spec.template.spec.volumes[] | select(.csi) | .csi.volumeAttributes.secretProviderClass' "$w" | grep .)" = db-secret ]
  [ "$(yq -N 'select(.kind == "Deployment") | .spec.template.spec.containers[0].volumeMounts[] | select(.name == "platform-secret-*") | .mountPath' "$w" | grep .)" = /secrets/db ]
  # Without a claim, nothing, whatever its values say.
  rm "$SVC/deploy/base/claims/secret.yaml"
  CHART_DIR="$INFRA/charts/workload" TARGETS_DIR="$INFRA/platform/targets" PROVIDERS=kind render
  ! grep -q 'csi:' "$w" || false
}

@test "the management cluster never gets tenant output" {
  yq -i '(.clusters[] | select(.cluster == "loc-mgmt")).tenants = ["team/a"]' "$INVENTORY"
  render
  [ "$status" -eq 0 ]
  [ -z "$(find "$GITOPS_DIR/clusters" -path '*loc-mgmt*' -not -path '*/_hub/*' -print -quit)" ]
}

@test "tenancy: an image has to be signed by our build, from the tenant's repository or the platform's" {
  REPOSITORY=Team/A render
  t="$GITOPS_DIR/clusters/kind/production/us-east/loc-us/_cluster/tenants/team--a/_tenant.yaml"
  policy() { yq -N "select(.kind == \"NamespacedImageValidatingPolicy\") | $1" "$t"; }
  [ "$(policy .metadata.namespace)" = team--a ]
  ours="$(yq .repository "$INFRA/platform/inventory/platform.yaml")"
  [ "$(policy .spec.validationConfigurations.mutateDigest)" = false ]
  # As GitHub writes the name: the check is case-sensitive.
  [ "$(policy '.spec.attestors[] | .name + "=" + .cosign.keyless.additionalExtensions.githubWorkflowRepository' | xargs)" = "tenant=Team/A platform=$ours" ]
  [ "$(policy '.spec.attestors[].cosign.keyless.identities[] | .issuer + " " + .subject' | sort -u)" = "https://token.actions.githubusercontent.com https://github.com/$ours/.github/workflows/build.yml@refs/heads/main" ]
}

@test "tenancy: this machine's signing key is trusted on kind clusters, and nowhere else" {
  mkdir -p "$T/signing"; echo local-key >"$T/signing/cosign.pub"
  render
  attestors() { yq -N 'select(.kind == "NamespacedImageValidatingPolicy") | .spec.attestors[].cosign | keys | .[]' "$GITOPS_DIR"/clusters/$1/*/*/*/_cluster/tenants/team--a/_tenant.yaml | sort -u | xargs; }
  [ "$(attestors kind)" = "ctlog key keyless" ]   # next to our build on GitHub
  [ "$(attestors eks)" = keyless ]
  # Each of them is asked, or it would be trusted in name only.
  p="$GITOPS_DIR/clusters/kind/production/us-east/loc-us/_cluster/tenants/team--a/_tenant.yaml"
  [[ "$(yq -N 'select(.kind == "NamespacedImageValidatingPolicy") | .spec.validations[].expression' "$p")" == *"[attestors.laptop, attestors.tenant, attestors.platform]"* ]] || false
}

@test "images: a kind cluster gets them from this machine if it signs them, or else from GitHub" {
  registry() { yq .data.imageRegistry "$(out "$1")/workload.yaml"; }
  render; [ "$(registry kind/production/us-east/loc-us)" = "ghcr.io/$(yq '.repository | sub("/.*", "") | downcase' "$INFRA/platform/inventory/platform.yaml")" ]
  eks="$(registry eks/production/us-east/eks-us)"; [[ "$eks" != ghcr.io/* ]] || false
  mkdir -p "$T/signing"; echo local-key >"$T/signing/cosign.pub"
  render; [ "$(registry kind/production/us-east/loc-us)" = registry.example.test ]
  [ "$(registry eks/production/us-east/eks-us)" = "$eks" ]
}

@test "tenancy: copies have to run on different machines in production, not elsewhere and not on kind" {
  render
  spread() { yq -N 'select(.kind == "Namespace") | .metadata.labels."stonekey.xyz/spread"' "$GITOPS_DIR"/clusters/$1/*/*/_cluster/tenants/team--a/_tenant.yaml | sort -u | xargs; }
  [ "$(spread eks/production)" = required ]
  [ "$(spread eks/development)" = null ]; [ "$(spread kind/production)" = null ]
}

# A chart with a Deployment, whose size comes from the service's values.
sized_chart() {
  cp -R "$CHART_DIR" "$T/sized"; export CHART_DIR="$T/sized"
  cat >"$CHART_DIR/templates/size.yaml" <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata: { name: {{ .Release.Name }} }
spec:
  replicas: {{ .Values.copies | default 2 }}
  strategy: { rollingUpdate: { maxSurge: {{ .Values.surge | default "25%" }} } }
  template: { spec: { containers: [{ name: a, resources: { requests: { cpu: {{ .Values.cpu | default "500m" }}, memory: {{ .Values.memory | default "512Mi" }} } } }] } }
{{- with .Values.most }}
---
kind: HorizontalPodAutoscaler
spec: { maxReplicas: {{ . }} }
{{- end }}
EOF
}
over() { [ "$status" -ne 0 ] && [[ "$output" == *"$1"* ]] || { echo "$output"; return 1; }; }

@test "quota: every tenant namespace gets one, by environment, and pods without a size get a small one" {
  render; [ "$status" -eq 0 ]
  q() { yq -N 'select(.kind == "ResourceQuota") | .spec.hard | [."requests.cpu", ."requests.memory", .pods] | join(" ")' "$GITOPS_DIR"/clusters/$1/*/*/_cluster/tenants/team--a/_tenant.yaml | grep . | sort -u; }
  [ "$(q eks/development)" = "2 2Gi 10" ]; [ "$(q eks/production)" = "4 4Gi 20" ]; [ "$(q kind/production)" = "4 4Gi 20" ]
  # Without this, Kubernetes refuses a pod that doesn't say how much it needs.
  [ "$(yq -N 'select(.kind == "LimitRange") | .spec.limits[0] | .type + " " + (.defaultRequest | keys | join(","))' "$GITOPS_DIR"/clusters/eks/production/*/*/_cluster/tenants/team--a/_tenant.yaml | grep . | sort -u)" = "Container cpu,memory" ]
}

@test "quota: a tenant gets more where it is listed, with a reason, and only there" {
  yq -i '.tenants."team/a".production = {"cpu": 12, "reason": "load test"}' "$QUOTAS"
  render; echo "$output"; [ "$status" -eq 0 ]
  q() { yq -N 'select(.kind == "ResourceQuota") | .spec.hard | [."requests.cpu", ."requests.memory", .pods] | join(" ")' "$GITOPS_DIR"/clusters/eks/$1/*/*/_cluster/tenants/team--a/_tenant.yaml | grep . | sort -u; }
  [ "$(q production)" = "12 4Gi 20" ]; [ "$(q development)" = "2 2Gi 10" ]
  yq -i 'del(.tenants."team/a".production.reason)' "$QUOTAS"
  render; over "team/a: more quota in production needs a reason"
}

@test "quota: a service that asks for too much fails before anything is written" {
  sized_chart; render; echo "$output"; [ "$status" -eq 0 ]
  before="$(git -C "$GITOPS_DIR" rev-parse HEAD)"
  no() { printf '%s\n' "$1" >"$SVC/deploy/base/values.yaml"; render; over "$2"; }
  no '{ copies: 5000, cpu: 1m, memory: 1Mi }' "pods"
  no '{ copies: 3, cpu: 1 }' "4 CPUs, and may have 2" # the fourth is there while it is updated
  no '{ copies: 2, memory: 1Gi, cpu: 1m }' "of memory"
  no '{ copies: 2, most: 4, cpu: 500m }' "2.5 CPUs, and may have 2" # as many as it can grow to
  no '{ copies: 2, cpu: lots }' "can't read"
  [ "$(git -C "$GITOPS_DIR" rev-parse HEAD)" = "$before" ]
  printf '%s\n' '{ copies: 3, cpu: 500m, memory: 256Mi }' >"$SVC/deploy/base/values.yaml"
  render; echo "$output"; [ "$status" -eq 0 ] # exactly the limit
}

@test "quota: a tenant's services count together, and other tenants' don't" {
  sized_chart; rm -r "$SVC/deploy/base/claims"; printf '%s\n' '{ copies: 2, cpu: 500m }' >"$SVC/deploy/base/values.yaml"
  render; [ "$status" -eq 0 ]
  render; echo "$output"; [ "$status" -eq 0 ] # itself isn't counted twice
  sed -i.bak 's/name: api/name: web/' "$SVC/catalog-info.yaml"
  render; over "2.5 CPUs, and may have 2"
  sed -i.bak 's#Team/a#team/b#' "$SVC/catalog-info.yaml"
  render; echo "$output"; [ "$status" -eq 0 ]
}

@test "quota: the real file gives every environment one, and every exception says why" {
  f="$INFRA/platform/inventory/quotas.yaml"; r="$INFRA/platform/inventory/regions.yaml"
  [ "$(yq '.environments | keys | sort | join(" ")' "$f")" = "$(yq '.environments | keys | sort | join(" ")' "$r")" ]
  [ "$(yq '[.environments[] | select((.cpu and .memory and .pods) | not)] | length' "$f")" = 0 ]
  [ -z "$(yq '.tenants[] | to_entries[] | select(.value.reason // "" == "") | .key' "$f")" ]
  [ -z "$(comm -23 <(yq '.tenants[] | keys | .[]' "$f" | sort -u) <(yq '.environments | keys | .[]' "$f" | sort))" ]
}

@test "tenancy: an unsigned image is refused in production and on kind clusters, elsewhere reported" {
  unsigned() { # <provider>/<env>: the policy's action, what happens when Kyverno can't answer, and the label image-build goes by
    yq -N '(select(.kind == "NamespacedImageValidatingPolicy") | .spec | .validationActions[] + " " + .failurePolicy), (select(.kind == "Namespace") | .metadata.labels."stonekey.xyz/unsigned-images")' \
      "$GITOPS_DIR"/clusters/$1/*/*/_cluster/tenants/team--a/_tenant.yaml | sort -u | xargs; }
  render
  [ "$(unsigned eks/production)" = "Deny Fail refused" ]
  [ "$(unsigned eks/development)" = "Audit Ignore reported" ]
  [ "$(unsigned kind/development)" = "Deny Fail refused" ]
  mkdir -p "$T/signing"; echo local-key >"$T/signing/cosign.pub"
  render
  [ "$(unsigned kind/production)" = "Deny Fail refused" ]
  [ "$(unsigned eks/development)" = "Audit Ignore reported" ]
}

@test "tenancy: workload cluster gets the Namespace and its network rules; the hub gets Namespace + AppProjects" {
  render
  t="$GITOPS_DIR/clusters/kind/production/us-east/loc-us/_cluster/tenants/team--a/_tenant.yaml"
  [ -f "$t" ]
  [ "$(yq -N '.kind' "$t" | xargs)" = "Namespace NetworkPolicy ResourceQuota LimitRange Role RoleBinding NamespacedImageValidatingPolicy" ]   # no AppProject (no Argo CD there)
  [ "$(yq -N 'select(.kind == "Namespace") | .metadata.labels."pod-security.kubernetes.io/enforce"' "$t")" = restricted ]
  # Matches the Gateway listener's allowedRoutes selector (platform/gateway/gateway.yaml).
  [ "$(yq -N 'select(.kind == "Namespace") | .metadata.labels."stonekey.xyz/gateway-access"' "$t")" = true ]
  # Closed in both directions, except for exactly these.
  diff - <(yq 'select(.kind == "NetworkPolicy") | del(.apiVersion, .kind) | (.. | select(tag == "!!map" or tag == "!!seq")) style=""' "$t") <<'EOF'
metadata:
  name: tenant
  namespace: team--a
spec:
  podSelector: {}
  policyTypes:
    - Ingress
    - Egress
  ingress:
    - from:
        - podSelector: {}
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: envoy-gateway-system
  egress:
    - to:
        - podSelector: {}
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - protocol: UDP
          port: 53
        - protocol: TCP
          port: 53
EOF

  h="$GITOPS_DIR/clusters/_hub/loc-mgmt/tenants/team--a/_tenant.yaml"
  [ -f "$h" ]
  [ "$(yq 'select(.kind=="Namespace") | .metadata.labels."pod-security.kubernetes.io/enforce"' "$h")" = restricted ]
  # One document per file first: yq prints an empty result for the non-matching Namespace doc.
  ap="$T/appproject.yaml"; yq 'select(.kind=="AppProject" and .metadata.name=="team--a")' "$h" >"$ap"
  [ "$(yq '.metadata.namespace' "$ap")" = argocd ]
  [ "$(yq -N 'select(.kind=="AppProject") | .metadata.finalizers[0]' "$h" | sort | uniq -c | awk '{print $1, $2}')" = "2 resources-finalizer.argocd.argoproj.io" ]
  [ "$(yq '[.spec.destinations[].namespace] | unique | join(",")' "$ap")" = team--a ]
  [ "$(yq '[.spec.destinations[].name] | sort | join(",")' "$ap")" = loc-dev,loc-eu,loc-us ]
  [ "$(yq '.spec.clusterResourceWhitelist | length' "$ap")" = 0 ]
  # Exactly the kinds the real chart renders, so a new template has to be added here on purpose.
  [ "$(yq '.spec.namespaceResourceWhitelist[] | .group + " " + .kind' "$ap" | sort)" = \
    "$(yq -N '(.apiVersion | sub("/?v[0-9][a-z0-9]*$", "")) + " " + .kind' <(grep -hE '^(apiVersion|kind):' "$INFRA"/charts/workload/templates/*.yaml | sed 's/^apiVersion/---\n&/') | sort)" ]
  # Claims: the only project that reaches the hub, and only for the platform's claim APIs. The dot
  # keeps it apart from every tenant's own project: a namespace can't contain one.
  yq 'select(.kind=="AppProject" and .metadata.name=="team--a.claims")' "$h" >"$ap"
  [ "$(yq -o=json -I=0 '.spec.destinations' "$ap")" = '[{"server":"https://kubernetes.default.svc","namespace":"team--a"}]' ]
  [ "$(yq -o=json -I=0 '.spec.namespaceResourceWhitelist' "$ap")" = '[{"group":"platform.stonekey.xyz","kind":"Bucket"},{"group":"platform.stonekey.xyz","kind":"Secret"}]' ]
  [ "$(yq '.spec.clusterResourceWhitelist | length' "$ap")" = 0 ]
  # The other hub: workload clusters by registered name.
  yq 'select(.kind=="AppProject" and .metadata.name=="team--a")' "$GITOPS_DIR/clusters/_hub/hub/tenants/team--a/_tenant.yaml" >"$ap"
  [ "$(yq '[.spec.destinations[] | select(has("name")) | .name] | sort | join(",")' "$ap")" = eks-dev,eks-eu,eks-us ]
}

@test "tenancy: Argo CD deploys a tenant with an identity that can only make what its project allows, in its own namespace" {
  render; [ "$status" -eq 0 ]
  hub="$GITOPS_DIR/clusters/_hub/loc-mgmt/tenants/team--a/_tenant.yaml"; cluster="$GITOPS_DIR/clusters/kind/production/us-east/loc-us/_cluster/tenants/team--a/_tenant.yaml"
  as() { P="$1" yq -N 'select(.kind == "AppProject" and .metadata.name == strenv(P)) | .spec.destinationServiceAccounts[] | .server + " " + .namespace + " " + .defaultServiceAccount' "$hub" | grep .; }
  [ "$(as team--a)" = "* team--a tenant-deployers:team--a" ]
  [ "$(as team--a.claims)" = "https://kubernetes.default.svc team--a tenant-deployers:team--a" ]
  for f in "$hub" "$cluster"; do
    [ "$(yq -N 'select(.kind == "RoleBinding") | .metadata.namespace + " " + .roleRef.kind + "/" + .roleRef.name + " " + .subjects[0].kind + " " + .subjects[0].namespace + ":" + .subjects[0].name + " " + (.subjects | length)' "$f" | grep .)" = "team--a Role/deployer ServiceAccount tenant-deployers:team--a 1" ]
  done
  # Groups it may change things in, with how many kinds: the same as its project's list. Reading more is fine, but never Secrets.
  changes() { yq -N 'select(.kind == "Role") | .rules[] | select(.verbs | contains(["create"])) | (.apiGroups[0]) as $g | .resources[] | $g + " " + .' "$1" | grep . | sort; }
  listed() { P="$1" yq -N 'select(.kind == "AppProject" and .metadata.name == strenv(P)) | .spec.namespaceResourceWhitelist[] | .group + " " + (.kind | downcase) + "s"' "$hub" | grep . | sort; }
  some="$(changes "$cluster")"; [ -n "$some" ]; [ "$some" = "$(listed team--a)" ]; [ "$(changes "$hub")" = "$(listed team--a.claims)" ]
  [ -z "$(yq -N 'select(.kind == "Role") | .rules[] | select((.apiGroups[] == "") and (.resources[] | test("^(secrets|[*]|configmaps|pods/exec)$"))) | .resources[]' "$hub" "$cluster" | grep . )" ]
  [ -z "$(yq -N 'select(.kind == "Role") | .rules[].verbs[] | select(test("[*]|escalate|bind|impersonate"))' "$hub" "$cluster" | grep .)" ]
}

@test "moving to regional removes old region output and prunes its tenancy" {
  render
  [ -f "$GITOPS_DIR/clusters/kind/production/us-east/loc-us/_cluster/tenants/team--a/_tenant.yaml" ]
  envdir production $'placement:\n  regions: [eu-central]\n  regionalUnlock: "x"'
  render
  [ "$status" -eq 0 ]
  [ ! -d "$(out kind/production/us-east/loc-us)" ]
  [ ! -f "$GITOPS_DIR/clusters/kind/production/us-east/loc-us/_cluster/tenants/team--a/_tenant.yaml" ]
  [ -f "$GITOPS_DIR/clusters/_hub/loc-mgmt/tenants/team--a/_tenant.yaml" ]   # still placed on other kind clusters
}

@test "no cluster hosts the namespace in a placed region: fails" {
  yq -i '(.clusters[] | select(.region == "us-east")).tenants = ["someone-else"]' "$INVENTORY"
  render
  [ "$status" -ne 0 ]; [[ "$output" == *"no cluster in any provider hosts team/a"* ]] || false
}

@test "pinning: a cluster with a tenants list takes only those repositories" {
  yq -i '(.clusters[] | select(.region == "us-east")).tenants = ["team/a", "other/x"]' "$INVENTORY"
  render
  [ "$status" -eq 0 ]
  # A longer name that contains ours is someone else.
  yq -i '(.clusters[] | select(.region == "us-east")).tenants = ["team/ab"]' "$INVENTORY"
  render
  [ "$status" -ne 0 ]; [[ "$output" == *"hosts team/a"* ]] || false
}

@test "identity: REPOSITORY from the delivery workflow beats the tenant's own file" {
  REPOSITORY=real/owner render
  [ "$status" -eq 0 ]
  [ -d "$GITOPS_DIR/clusters/kind/production/us-east/loc-us/real/owner/api" ]
  [ ! -e "$GITOPS_DIR/clusters/kind/production/us-east/loc-us/team" ]
}

@test "identity: repositories that would share a namespace never do" {
  REPOSITORY=a-b/c render; [ "$status" -eq 0 ]
  REPOSITORY=a/b-c render; [ "$status" -eq 0 ]
  [ -f "$GITOPS_DIR/clusters/_hub/loc-mgmt/tenants/a-b--c/_tenant.yaml" ]
  [ -f "$GITOPS_DIR/clusters/_hub/loc-mgmt/tenants/a--b-c/_tenant.yaml" ]
}

@test "identity: names that can't form a safe namespace are rejected" {
  for r in argocd ../x/y a--b/c a-/b a/b/c a/.. a/b--c a/b_c a/b.c "a/$(printf 'x%.0s' $(seq 1 61))"; do
    REPOSITORY="$r" render
    [ "$status" -ne 0 ] || { echo "accepted $r"; return 1; }
    [[ "$output" == *"repository '$r'"* ]] || { echo "$output"; return 1; }
    [ ! -d "$GITOPS_DIR/clusters" ]
  done
}

@test "identity: service names Kubernetes or Argo CD can't use are rejected" {
  for n in a.b 1a a- A ../x a/b x--claims; do
    N="$n" yq -i '.metadata.name = strenv(N)' "$SVC/catalog-info.yaml"
    render
    [ "$status" -ne 0 ] || { echo "accepted $n"; return 1; }
    [[ "$output" == *"service name '$n'"* ]] || { echo "$output"; return 1; }
    [ ! -d "$GITOPS_DIR/clusters" ]
  done
}

@test "repository ID: a renamed repository keeps its folder and namespace" {
  REPOSITORY=team/old REPOSITORY_ID=42 render; [ "$status" -eq 0 ]
  REPOSITORY=newteam/new REPOSITORY_ID=42 render; [ "$status" -eq 0 ]
  [[ "$output" == *"newteam/new was deployed as team/old"* ]] || false
  [ -f "$GITOPS_DIR/clusters/kind/production/us-east/loc-us/team/old/api/workload.yaml" ]
  [ ! -e "$GITOPS_DIR/clusters/kind/production/us-east/loc-us/newteam" ]
}

@test "repository ID: a different repository can't take over a name" {
  REPOSITORY=team/a REPOSITORY_ID=42 render; [ "$status" -eq 0 ]
  before="$(git -C "$GITOPS_DIR" rev-parse HEAD)"
  for id in 4 421 ""; do
    REPOSITORY=team/a REPOSITORY_ID=$id render
    [ "$status" -ne 0 ]; [[ "$output" == *"team/a belongs to repository ID 42"* ]] || false
  done
  REPOSITORY=team/a REPOSITORY_ID=x render; [ "$status" -ne 0 ]
  [ "$(git -C "$GITOPS_DIR" rev-parse HEAD)" = "$before" ]
}

@test "repository ID: the name stays reserved after the last service is gone" {
  REPOSITORY=team/gone REPOSITORY_ID=42 render; [ "$status" -eq 0 ]
  rm -rf "$GITOPS_DIR"/clusters/*/*/*/*/team/gone
  REPOSITORY=team/other REPOSITORY_ID=7 render; [ "$status" -eq 0 ]
  REPOSITORY=team/gone REPOSITORY_ID=8 render
  [ "$status" -ne 0 ]; [[ "$output" == *"belongs to repository ID 42"* ]] || false
}

@test "gitops repo: one bot commit per change, none when unchanged, hand commits refused" {
  render; render
  [ "$(git -C "$GITOPS_DIR" log --format=%an | sort -u)" = stonekey-bot ]
  [ "$(git -C "$GITOPS_DIR" rev-list --count HEAD)" -eq 2 ]   # init + one render
  [[ "$output" == *"no changes"* ]] || false
  echo x >"$GITOPS_DIR/hand.txt"; git -C "$GITOPS_DIR" add hand.txt
  run git -C "$GITOPS_DIR" -c user.name=someone -c user.email=s@x commit -m hand
  [ "$status" -ne 0 ]; [[ "$output" == *"hand commits are not allowed"* ]] || false
}

@test "PROVIDERS=kind: skips an EKS-only env, keeps EKS output, still fails on unhostable regions" {
  render
  eks_before="$(cat "$(out eks/production/us-east/eks-us)/workload.yaml")"
  printf '  beta: { regions: [eu-west] }\n' >>"$REGIONS"
  printf '  - { provider: eks, env: beta, region: eu-west, cluster: eks-beta, target: eks, hub: hub, storage: s3 }\n' >>"$INVENTORY"
  envdir development 'logLevel: debug'
  PROVIDERS=kind run "$INFRA/platform/render/stonekey-render.sh" "$SVC"
  [ "$status" -eq 0 ]
  [ "$(val kind/development/eu-west/loc-dev logLevel)" = debug ]
  [ ! -e "$(out kind/beta/eu-west/eks-beta)" ]
  [ "$(cat "$(out eks/production/us-east/eks-us)/workload.yaml")" = "$eks_before" ]
  # A region no provider hosts is still an error, even when that provider isn't rendered.
  printf '  acceptance: { regions: [eu-central] }\n' >>"$REGIONS"
  PROVIDERS=kind run "$INFRA/platform/render/stonekey-render.sh" "$SVC"
  [ "$status" -ne 0 ]
  [[ "$output" == *"acceptance/eu-central: no cluster in any provider hosts team/a"* ]] || false
}

@test "a chart that changes a Deployment's selector fails before anything is written" {
  export CHART_DIR="$T/chart"; cp -R "$INFRA/charts/workload" "$CHART_DIR"; export TARGETS_DIR="$INFRA/platform/targets"
  printf 'image: { name: api, tag: "1" }\n' >"$SVC/deploy/base/values.yaml"
  render; echo "$output"; [ "$status" -eq 0 ]
  # Another label on the pods is fine.
  sed -i.bak 's/^{{- define "workload.podLabels" -}}/&\nextra: "1"/' "$CHART_DIR/templates/_helpers.tpl"
  render; echo "$output"; [ "$status" -eq 0 ]
  grep -q 'extra: "1"' "$(out kind/development/eu-west/loc-dev)/workload.yaml"
  before="$(git -C "$GITOPS_DIR" rev-parse HEAD)"
  sed -i.bak 's/^{{- define "workload.selectorLabels" -}}/&\nmore: "1"/' "$CHART_DIR/templates/_helpers.tpl"
  render; echo "$output"; [ "$status" -ne 0 ]
  [[ "$output" == *"changes the selector of Deployment api"* ]] || false
  [ "$(git -C "$GITOPS_DIR" rev-parse HEAD)" = "$before" ]; [ -z "$(git -C "$GITOPS_DIR" status --porcelain)" ]
}

@test "GITOPS_MODE=monorepo: writes into a plain directory, no git init, no commit" {
  export GITOPS_DIR="$T/mono/deploy"; mkdir -p "$T/mono"
  git -C "$T/mono" init -q
  GITOPS_MODE=monorepo run "$INFRA/platform/render/stonekey-render.sh" "$SVC"
  [ "$status" -eq 0 ]
  [ -f "$GITOPS_DIR/clusters/kind/production/us-east/loc-us/team/a/api/workload.yaml" ]
  [ ! -e "$GITOPS_DIR/.git" ]
  [ -z "$(git -C "$T/mono" log --oneline 2>/dev/null)" ]
}

@test "a cluster without a valid storage fails" {
  for v in null '"nfs"'; do
    V="$v" yq -i '(.clusters[] | select(.cluster == "loc-dev")).storage = env(V)' "$INVENTORY"
    render
    [ "$status" -ne 0 ]; [[ "$output" == *"cluster loc-dev needs storage: s3, gcs or s3-compatible"* ]] || { echo "$output"; return 1; }
    [ ! -d "$GITOPS_DIR/clusters" ]
  done
}

@test "a region with no mapping for a cluster's provider fails" {
  yq -i 'del(.regions."eu-central".providers.kind)' "$REGIONS"
  render
  [ "$status" -ne 0 ]
  [[ "$output" == *"region 'eu-central' has no mapping for provider 'kind' (cluster loc-eu)"* ]] || false
  [ ! -d "$GITOPS_DIR/clusters" ]
}

@test "identity carries the provider's region for the logical region" {
  render
  [ "$status" -eq 0 ]
  [ "$(val kind/production/us-east/loc-us region)" = us-east ]
  [ "$(val kind/production/us-east/loc-us providerRegion)" = us-east-1 ]
  [ "$(val eks/production/eu-central/eks-eu providerRegion)" = eu-central-1 ]
}

@test "claims: storage label and compositionSelector come from the inventory and can't be spoofed" {
  printf 'apiVersion: platform.stonekey.xyz/v1alpha1\nkind: Bucket\nmetadata:\n  name: assets\n  labels:\n    stonekey.xyz/storage: gcs\n    stonekey.xyz/provider: gke\nspec:\n  crossplane:\n    compositionSelector:\n      matchLabels: { stonekey.xyz/storage: gcs, other: x }\n' \
    >"$SVC/deploy/base/claims/bucket.yaml"
  render
  [ "$status" -eq 0 ]
  sel='.spec.crossplane.compositionSelector.matchLabels | to_entries | map(.key + "=" + .value) | join(",")'
  while read -r path cluster storage; do
    b="$(out "$path/$cluster")/claims/bucket.yaml"
    [ "$(yq '.metadata.labels | ."stonekey.xyz/storage" + " " + ."stonekey.xyz/provider"' "$b")" = "$storage ${path%%/*}" ]
    [ "$(yq "$sel" "$GITOPS_DIR/clusters/$path"/_buckets/*.yaml)" = "stonekey.xyz/storage=$storage" ]
  done <<<"kind/production/us-east loc-us s3
kind/production/eu-central loc-eu s3-compatible
eks/production/us-east eks-us s3"
}

@test "dnsTarget from the inventory lands in the platform identity (dns.target)" {
  yq -i '(.clusters[] | select(.cluster == "eks-us")).dnsTarget = "lb.example.com"' "$INVENTORY"
  render
  [ "$status" -eq 0 ]
  [ "$(val eks/production/us-east/eks-us dnsTarget)" = lb.example.com ]
}

network() { rm -rf "$SVC/deploy/base/claims"; yq -i "$1" "$SVC/deploy/base/values.yaml"; } # change the base values
rules="clusters/kind/production/us-east/loc-us/_cluster/tenants/team--a"

@test "network: a service without a list or a claim gets no extra rules" {
  rm -r "$SVC/deploy/base/claims"
  render; [ "$status" -eq 0 ]
  [ ! -e "$GITOPS_DIR/$rules/api.yaml" ]
}

@test "network: listed tenants and ranges open, for this service only" {
  network '.network = {"allowFrom": ["Acme/orders"], "allowTo": {"tenants": ["acme/payments"], "ranges": [{"cidr": "203.0.113.0/24", "port": 5432}]}}'
  render; [ "$status" -eq 0 ]
  diff - <(yq 'del(.apiVersion) | (.. | select(tag == "!!map" or tag == "!!seq")) style="" | ... comments=""' "$GITOPS_DIR/$rules/api.yaml") <<'EOF'
kind: NetworkPolicy
metadata:
  name: api
  namespace: team--a
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/instance: api
  policyTypes:
    - Ingress
    - Egress
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: acme--orders
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: acme--payments
    - to:
        - ipBlock:
            cidr: 203.0.113.0/24
      ports:
        - protocol: TCP
          port: 5432
EOF
}

@test "network: an environment replaces the base list, and an emptied list closes again" {
  network '.network.allowFrom = ["acme/orders"]'
  mkdir -p "$SVC/deploy/env/production"
  echo 'network: { allowFrom: [acme/other] }' >"$SVC/deploy/env/production/values.yaml"
  render; [ "$status" -eq 0 ]
  [ "$(grep -c acme--other "$GITOPS_DIR/$rules/api.yaml")" -eq 1 ]
  [ "$(grep -c acme--orders "$GITOPS_DIR/$rules/api.yaml")" -eq 0 ]
  echo 'network: { allowFrom: [] }' >"$SVC/deploy/env/production/values.yaml"
  render; [ "$status" -eq 0 ]
  [ ! -e "$GITOPS_DIR/$rules/api.yaml" ]
}

@test "network: refuses bad tenants, and ranges that reach the platform" {
  refuses() { network ".network = $1"; render; echo "$1: $output"; [ "$status" -ne 0 ]; grep -q "$2" <<<"$output"; [ ! -e "$GITOPS_DIR/$rules/api.yaml" ]; }
  for t in payments '*/*' 'acme/pay--ments' 'acme/pay ments' ''; do refuses "{\"allowFrom\": [\"$t\"]}" "must be <org>/<repo>"; done
  for c in 0.0.0.0/0 10.1.2.3/32 8.0.0.0/5 172.20.0.0/16 192.168.0.0/16 169.254.169.254/32 100.64.1.0/24 127.0.0.1/32; do
    refuses "{\"allowTo\": {\"ranges\": [{\"cidr\": \"$c\", \"port\": 443}]}}" "private or reserved"
  done
  for c in 203.0.113.0 203.0.113.0/33 203.0.113.256/32 203.0.113.010/32 2001:db8::/32 ''; do
    refuses "{\"allowTo\": {\"ranges\": [{\"cidr\": \"$c\", \"port\": 443}]}}" "must be an IPv4 range"
  done
  for port in 0 65536 '"https"' null; do refuses "{\"allowTo\": {\"ranges\": [{\"cidr\": \"203.0.113.0/24\", \"port\": $port}]}}" "needs a port"; done
}

@test "network: listed names open on 443, and never lead to a private address" {
  network '.network.allowTo.hosts = ["API.stripe.com", "example.com"]'
  render; [ "$status" -eq 0 ]
  diff - <(yq '(.. | select(tag == "!!map" or tag == "!!seq")) style="" | ... comments=""' "$GITOPS_DIR/$rules/api.yaml") <<'EOF'
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: api
  namespace: team--a
spec:
  endpointSelector:
    matchLabels:
      app.kubernetes.io/instance: api
  egress:
    - toEndpoints:
        - matchLabels:
            k8s:io.kubernetes.pod.namespace: kube-system
            k8s-app: kube-dns
      toPorts:
        - ports:
            - port: "53"
              protocol: ANY
          rules:
            dns:
              - matchPattern: '*'
    - toFQDNs:
        - matchName: api.stripe.com
        - matchName: example.com
      toPorts:
        - ports:
            - port: "443"
              protocol: TCP
  egressDeny:
    - toCIDR:
        - 0.0.0.0/8
        - 10.0.0.0/8
        - 100.64.0.0/10
        - 127.0.0.0/8
        - 169.254.0.0/16
        - 172.16.0.0/12
        - 192.168.0.0/16
        - 224.0.0.0/3
      toPorts:
        - ports:
            - port: "443"
              protocol: TCP
EOF
  # With the plain rules, in one file.
  network '.network.allowFrom = ["acme/orders"]'
  render; [ "$status" -eq 0 ]
  [ "$(yq -N '.kind' "$GITOPS_DIR/$rules/api.yaml" | xargs)" = "NetworkPolicy CiliumNetworkPolicy" ]
}

@test "network: refuses names that aren't exact, or aren't on the internet" {
  for h in '*.stripe.com' stripe 203.0.113.7 'api.stripe.com.' 'https://api.stripe.com' 'a_b.com' '-a.com' 'a b.com' '' \
           metadata.google.internal kubernetes.default.svc.cluster.local x.localhost; do
    network ".network.allowTo.hosts = [\"$h\"]"; render; echo "$h: $output"
    [ "$status" -ne 0 ]; grep -q "exact public name" <<<"$output"; [ ! -e "$GITOPS_DIR/$rules/api.yaml" ]
  done
}

@test "network: a claimed bucket's storage opens by itself, for this service, and closes with the claim" {
  sed -i.bak '/cluster: eks-dev/s/storage: s3 /storage: gcs, project: { id: dev, number: "1" } /' "$INVENTORY"
  # The whole rule, without its DNS part.
  opened() { yq -N -o json -I0 'select(.kind == "CiliumNetworkPolicy") | .spec | del(.egress[0])' "$GITOPS_DIR/clusters/$1/_cluster/tenants/team--a/api.yaml"; }
  port() { echo "\"toPorts\":[{\"ports\":[{\"port\":\"$1\",\"protocol\":\"TCP\"}]}]"; }
  render; [ "$status" -eq 0 ]
  opened eks/production/us-east/eks-us; opened kind/production/us-east/loc-us
  [ "$(opened eks/production/us-east/eks-us)" = "{\"endpointSelector\":{\"matchLabels\":{\"app.kubernetes.io/instance\":\"api\"}},\"egress\":[{\"toFQDNs\":[{\"matchName\":\"s3.us-east-1.amazonaws.com\"},{\"matchPattern\":\"*.s3.us-east-1.amazonaws.com\"}],$(port 443)}]}" ]
  [ "$(opened eks/development/eu-west/eks-dev)" = "{\"endpointSelector\":{\"matchLabels\":{\"app.kubernetes.io/instance\":\"api\"}},\"egress\":[{\"toFQDNs\":[{\"matchName\":\"storage.googleapis.com\"},{\"matchPattern\":\"*.storage.googleapis.com\"}],$(port 443)}]}" ]
  [ "$(opened kind/production/us-east/loc-us)" = "{\"endpointSelector\":{\"matchLabels\":{\"app.kubernetes.io/instance\":\"api\"}},\"egress\":[{\"toServices\":[{\"k8sService\":{\"serviceName\":\"aws-emulator\",\"namespace\":\"aws-emulator\"}}],$(port 4566)}]}" ]
  [ "$(opened kind/production/eu-central/loc-eu)" = "{\"endpointSelector\":{\"matchLabels\":{\"app.kubernetes.io/instance\":\"api\"}},\"egress\":[{\"toServices\":[{\"k8sService\":{\"serviceName\":\"s3-compatible\",\"namespace\":\"s3-compatible\"}}],$(port 3900)}]}" ]
  rm -r "$SVC/deploy/base/claims"
  render; [ "$status" -eq 0 ]
  [ ! -e "$GITOPS_DIR/$rules/api.yaml" ]
}

@test "network: storage at an address the platform doesn't know stays closed, and says so" {
  sed -i.bak '/cluster: eks-us/s/storage: s3 /storage: s3-compatible /' "$INVENTORY"
  render; [ "$status" -eq 0 ]
  grep -q "^note: eks-us: api can't reach its bucket" <<<"$output"
  [ ! -e "$GITOPS_DIR/clusters/eks/production/us-east/eks-us/_cluster/tenants/team--a/api.yaml" ]
}

@test "owners: whoever owns * in CODEOWNERS may enter the tenant's secrets, and nobody else" {
  h="$GITOPS_DIR/clusters/_hub/loc-mgmt/tenants/team--a/_tenant.yaml"
  who() { yq -N 'select(.kind == "AuthBackendRole") | .spec.forProvider | .roleName + " " + (.boundClaims | to_entries | .[] | .key + "=" + .value)' "$h" | grep . || true; }
  render; [ "$status" -eq 0 ]; [ -z "$(who)" ]; ! grep -q 'kind: Policy' "$h" || false   # no file: nobody
  printf '%s\n' '* @old' '# * @comment' '*  @Bo @team/core amy@example.com @amy # note' '*.js @js' '/docs/ @docs' >"$SVC/CODEOWNERS"
  render; [ "$status" -eq 0 ]
  [ "$(who)" = "$(printf 'team--a preferred_username=Bo,amy\nteam--a.team groups=team:core')" ]
  # Only this tenant, and never to read a value back.
  [ "$(yq -N 'select(.kind == "Policy") | .spec.forProvider.policy' "$h" | grep .)" = 'path "secret/data/team--a/*" { capabilities = ["create", "update", "patch"] }
path "secret/metadata/team--a/*" { capabilities = ["read", "list"] }' ]
  printf '%s\n' '*.js @js' '* bad"name @x/y/z @' >"$SVC/CODEOWNERS"; render; [ "$status" -eq 0 ]; [ -z "$(who)" ]
  # GitHub looks in .github first, and then at no other file.
  mkdir "$SVC/.github"; echo '/x @x' >"$SVC/.github/CODEOWNERS"; echo '* @amy' >"$SVC/CODEOWNERS"; render; [ -z "$(who)" ]
}

@test "owners: in Argo CD, whoever owns * sees, re-syncs and restarts their own applications, and nothing more" {
  h="$GITOPS_DIR/clusters/_hub/loc-mgmt/tenants/team--a/_tenant.yaml"
  roles() { yq -N 'select(.kind == "AppProject") | .metadata.name + ": " + ((.spec.roles // []) | map((.groups | join(",")) + " | " + (.policies | join("; "))) | join(" / "))' "$h"; }
  render; [ "$status" -eq 0 ]; [ "$(roles)" = "$(printf 'team--a: \nteam--a.claims: ')" ]   # no file: nobody
  printf '%s\n' '* @Bo @team/core amy@example.com' '/docs/ @docs' >"$SVC/CODEOWNERS"
  render; [ "$status" -eq 0 ]
  want() { local p; echo "$1: Bo,team:core | $(for p in "applications, get" "applications, sync" "applications, action/apps/Deployment/restart" "logs, get"; do printf 'p, proj:%s:owners, %s, %s/*, allow; ' "$1" "$p" "$1"; done | sed 's/; $//')"; }
  [ "$(roles)" = "$(want team--a; want team--a.claims)" ]
}

@test "owners: everyone in CODEOWNERS may see the tenant in Grafana" {
  h="$GITOPS_DIR/clusters/_hub/loc-mgmt/tenants/team--a/_tenant.yaml"
  seen() { yq -N 'select(.kind == "Namespace") | .metadata.annotations."stonekey.xyz/viewers"' "$h"; }
  render; [ "$status" -eq 0 ]; [ -z "$(seen)" ]
  printf '%s\n' '# @comment' '* @old' '/docs/ @docs @team/core amy@example.com' '* @Bo' '/none/' >"$SVC/CODEOWNERS"
  render; [ "$status" -eq 0 ]; [ "$(seen)" = "Bo,docs,team:core" ]
}

@test "owners: whoever owns a service's folder in CODEOWNERS may enter that service's secrets only" {
  repo="$(dirname "$SVC")"; folder="$(basename "$SVC")"; h="$GITOPS_DIR/clusters/_hub/loc-mgmt/tenants/team--a"
  owners() { printf '%s\n' "$@" >"$repo/CODEOWNERS"; REPO_DIR="$repo" render; echo "$output"; [ "$status" -eq 0 ]; }
  who() { yq -N 'select(.kind == "AuthBackendRole") | .spec.forProvider | .roleName + " " + (.boundClaims | to_entries | .[] | .key + "=" + .value) + " " + .tokenPolicies[0]' "$1" | grep .; }
  owners '* @lead' "/$folder/ @old" "/$folder/ @amy @team/pay"
  [ "$(who "$h/_tenant.yaml")" = "team--a preferred_username=lead owners--team--a" ]
  [ "$(who "$h/api/_owners.yaml")" = "$(printf 'team--a--api preferred_username=amy owners--team--a--api\nteam--a--api.team groups=team:pay owners--team--a--api')" ]
  [ "$(yq -N 'select(.kind == "Policy") | .spec.forProvider | .name + "\n" + .policy' "$h/api/_owners.yaml" | grep .)" = 'owners--team--a--api
path "secret/data/team--a/api/*" { capabilities = ["create", "update", "patch"] }
path "secret/metadata/team--a/api/*" { capabilities = ["read", "list"] }' ]
  # Only the folder itself, written in full: nothing that merely covers it, is inside it or looks like it.
  owners '/** @x' "$folder/ @x" "/$folder @x" "/$folder/docs/ @x" "/$folder* @x" "/${folder}s/ @x" '*/ @x'
  [ ! -e "$h/api/_owners.yaml" ]
  owners "/$folder/ @amy"; [ -e "$h/api/_owners.yaml" ]; ! grep -q 'kind: Policy' "$h/_tenant.yaml" || false
  # The last line wins, also when it names nobody.
  owners "/$folder/ @amy" "/$folder/"; [ ! -e "$h/api/_owners.yaml" ]
}

hubs() { # production goes to a hub of its own, whatever the provider
  yq -i '(.clusters[] | select(.env == "production")).hub = "hub-production" |
    .clusters += [{"provider": "rke2", "role": "mgmt", "cluster": "hub-production", "git": "https://git.example/production"}]' "$INVENTORY"
}
hub_files() { (cd "$GITOPS_DIR/clusters/_hub/$1/tenants" && find . -name '*.yaml' | sort | xargs); }

@test "hubs: one serves several providers, and only its own clusters" {
  hubs; render; echo "$output"; [ "$status" -eq 0 ]
  [ "$(hub_files hub-production)" = "./team--a/_tenant.yaml ./team--a/api/production/eks-eu.yaml ./team--a/api/production/eks-us.yaml ./team--a/api/production/loc-us.yaml" ]
  [ "$(hub_files hub)" = "./team--a/_tenant.yaml ./team--a/api/development/eks-dev.yaml" ]
  project() { yq -N 'select(.kind == "AppProject" and .metadata.name == "team--a") | .spec' "$GITOPS_DIR/clusters/_hub/$1/tenants/team--a/_tenant.yaml"; }
  [ "$(project hub | yq '.destinations[].name')" = eks-dev ]
  [ "$(project hub-production | yq '[.destinations[].name] | sort | join(" ")')" = "eks-eu eks-us loc-eu loc-us" ]
  [ "$(project hub-production | yq '.sourceRepos[]')" = https://git.example/production ]
}

@test "hubs: a render of one provider leaves the others alone on the hub they share" {
  hubs; render; before="$(hub_files hub-production)"
  PROVIDERS=kind render; [ "$status" -eq 0 ]; [ "$(hub_files hub-production)" = "$before" ]
  rm -r "$SVC/deploy/base/claims"; PROVIDERS=kind render; [ "$status" -eq 0 ]
  [ "$(hub_files hub-production)" = "./team--a/_tenant.yaml ./team--a/api/production/eks-eu.yaml ./team--a/api/production/eks-us.yaml" ]
}

@test "hubs: a hub that no longer serves a tenant keeps nothing of it" {
  render; [ -d "$GITOPS_DIR/clusters/_hub/hub/tenants/team--a" ]
  yq -i '(.clusters[] | select(.provider == "eks" and .env)).hub = "loc-mgmt"' "$INVENTORY"
  render; [ "$status" -eq 0 ]; [ ! -e "$GITOPS_DIR/clusters/_hub/hub" ]
}

@test "hubs: refuses a cluster without one, and two for the same buckets" {
  cp "$INVENTORY" "$T/ok"
  no() { render; echo "$output"; [ "$status" -ne 0 ] && [[ "$output" == *"$1"* ]] && [ ! -e "$GITOPS_DIR/clusters" ] && cp "$T/ok" "$INVENTORY"; }
  yq -i 'del(.clusters[] | select(.cluster == "eks-dev") | .hub)' "$INVENTORY"; no "cluster eks-dev needs hub"
  yq -i '(.clusters[] | select(.cluster == "eks-dev")).hub = "eks-us"' "$INVENTORY"; no "cluster eks-dev needs hub"      # not a hub
  yq -i 'del(.clusters[] | select(.cluster == "hub") | .git)' "$INVENTORY"; no "needs hub: a cluster with role: mgmt and git"
  yq -i '(.clusters[] | select(.cluster == "eks-us")).hub = "loc-mgmt"' "$INVENTORY"; no "the clusters of eks/production need the same hub"
}

@test "chart: an approved one, in the current version or the one before" {
  R="$T/platform"; mkdir "$R"; cp -R "$INFRA/platform" "$INFRA/tenant" "$INFRA/claims" "$INFRA/local" "$R/"; mkdir -p "$R/charts"; cp -R "$CHART_DIR" "$R/charts/workload"
  unset CHART_DIR; INFRA="$R"; c="$R/charts/workload/Chart.yaml"
  g() { git -C "$R" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false -c tag.gpgsign=false "$@"; }
  g init -q
  release() { yq -i ".version = \"$1\"" "$c"; g add -A; g commit -qm "$1"; [ -z "${2:-}" ] || g tag "workload-v$1"; }
  release 0.8.0 tag; release 0.9.9 tag; release 0.9.10 tag; release 0.10.0 tag; release 0.10.1
  used() { yq '.chart.version + " " + .chart.source' "$(out "$1")/RENDER_INFO"; }
  render; [ "$status" -eq 0 ]; [ "$(used kind/production/us-east/loc-us)" = "0.10.1 charts/workload" ]
  # Each environment on its own, so a new version can be tried in development.
  printf 'chart: { name: workload, version: "0.9" }\n' >>"$SVC/deploy/base/values.yaml"; envdir development 'chart: { version: "0.10" }'
  render; echo "$output"; [ "$status" -eq 0 ]
  [ "$(used kind/production/us-east/loc-us)" = "0.9.10 tag workload-v0.9.10" ]; [ "$(used kind/development/eu-west/loc-dev)" = "0.10.1 charts/workload" ]
  refused() { envdir production "chart: $1"; before="$(cd "$GITOPS_DIR" && git rev-parse HEAD)"; render; echo "$output"; [ "$status" -ne 0 ]; [[ "$output" == *"$2"* ]] || return 1
    [ "$(cd "$GITOPS_DIR" && git rev-parse HEAD)" = "$before" ]; rm "$SVC/deploy/env/production/values.yaml"; }
  refused '{ version: "0.8" }' 'Use "0.10", or "0.9" for now'
  refused '{ version: "0.11" }' "isn't supported"
  refused '{ version: "0.9.10" }' "isn't supported"
  refused '{ name: redis }' "isn't approved. Use one of: workload"
  refused '{ name: ../platform }' "isn't approved"
  refused '"0.9"' "chart must be"
}

# --- where a service runs (docs/platform/where-a-service-runs.md) ---

runs() { # <providers> <environment>...: an empty values file each
  P="$1" yq -i '.placement.providers = env(P)' "$SVC/deploy/base/values.yaml"; shift
  rm -rf "$SVC/deploy/env"; for e in "$@"; do mkdir -p "$SVC/deploy/env/$e"; : >"$SVC/deploy/env/$e/values.yaml"; done
}
runs_in() { (cd "$GITOPS_DIR/clusters" && ls -d */*/*/*/team/a/api | cut -d/ -f1,2 | sort -u | xargs); }

@test "where: the providers it lists, and the environments it has a folder for, even with an empty file" {
  runs '[kind]' development; render; [ "$status" -eq 0 ]; [ "$(runs_in)" = kind/development ]
  rm -rf "$GITOPS_DIR"; runs '["*"]' development; render; [ "$(runs_in)" = "eks/development kind/development" ]
  rm -rf "$GITOPS_DIR"; runs '[kind, eks]' development production; PROVIDERS=kind render; [ "$(runs_in)" = "kind/development kind/production" ]
  rm -rf "$GITOPS_DIR"; runs '[kind]' development; PROVIDERS=eks render; [ "$status" -eq 0 ]; [ ! -e "$GITOPS_DIR/clusters" ]; grep -q "nothing to render" <<<"$output"
}

@test "where: a mistake fails, says what is possible and writes nothing" {
  no() { local says="$1"; shift; runs "$@"; render; [ "$status" -ne 0 ] && [[ "$output" == *"$says"* ]] && [ ! -e "$GITOPS_DIR/clusters" ] || { echo "$output"; return 1; }; }
  no "providers is empty. Use \"*\", or some of: eks kind" '[]' development
  no "no environment to run in. Add deploy/env/<environment>/values.yaml, which may be empty, for some of: development production" '[kind]'
  no "'azure' isn't one of: eks kind" '[kind, azure]' development
  no "staging: unknown environment" '[kind]' development staging
  no "kind has to be one of them" '[eks]' development
  yq -i '.environments.acceptance = {"regions": ["eu-west"]}' "$REGIONS"
  no "production needs deploy/env/acceptance" '[kind]' production
  no "acceptance: no cluster of kind" '[kind]' acceptance
  runs '[kind]' development; envdir development 'placement: { providers: [kind] }'; render; [ "$status" -ne 0 ]; grep -q "only be listed in deploy/base" <<<"$output"
}

@test "where: a provider without a cluster in an environment is skipped, and named" {
  sed -i.bak '/cluster: eks-dev/d' "$INVENTORY"
  runs '[kind, eks]' development; render; [ "$status" -eq 0 ]; [ "$(runs_in)" = kind/development ]; grep -qx "skipped: api, development: there is no eks cluster" <<<"$output"
}

@test "where: what isn't asked for any more keeps running exactly as it is, and is named" {
  render; [ "$status" -eq 0 ]; cp -R "$GITOPS_DIR/clusters" "$T/before"
  runs '[kind]' development; echo 'logLevel: warn' >>"$SVC/deploy/base/values.yaml"; render; [ "$status" -eq 0 ]
  [ "$(grep '^still running' <<<"$output")" = "$(printf 'still running, but not asked for any more: api, %s. Ask the platform to remove it\n' "development on eks" "production on eks" "production on kind")" ]
  [ "$(val kind/development/eu-west/loc-dev logLevel)" = warn ]
  # Its workload, claims, buckets, rules, and its cloud role on the hub.
  changed="$(diff -rq "$T/before" "$GITOPS_DIR/clusters" | grep -v /development/ || true)"; echo "$changed"; [ -z "$changed" ]
  diff -r "$T/before/eks/development" "$GITOPS_DIR/clusters/eks/development"
}
