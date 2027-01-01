#!/usr/bin/env bats
# stonekey deliver with the real chart, inventory and example service, against a scratch
# copy of this repo and its own "origin".

setup() {
  INFRA="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
  T="$BATS_TEST_TMPDIR"; R="$T/repo"; PATCH="$T/patch"
  export DEPLOY_DIR="$R" # on GitHub it is a repository of its own. Here the platform's files are next to it
  export REPOSITORY="Org/Repo" REPOSITORY_ID=42 SOURCE_SHA=abc123
  mkdir -p "$R/clusters" "$INFRA/build/.kubeconform-cache"
  cp -R "$INFRA/claims" "$INFRA/platform" "$INFRA/tenant" "$INFRA/charts" "$INFRA/local" "$INFRA/.gitleaks.toml" "$INFRA/.gitignore" "$R/"
  touch "$R/clusters/.gitkeep"
  git init -q --bare -b main "$T/origin"
  git -C "$R" init -q -b main
  git -C "$R" config user.name t; git -C "$R" config user.email t@example.com
  git -C "$R" remote add origin "$T/origin"
  # Already running in production: a delivery must leave it alone.
  prod=clusters/eks/production/us-east/eks-prod-use1/org/repo/example-api
  prodrole=clusters/_hub/hub-production/tenants/org--repo/example-api/production/eks-prod-use1.yaml
  add "$prod/workload.yaml"; add "$prodrole"
  git -C "$R" push -q origin main
  before="$(on_main rev-parse main)"
  mkdir "$R/build"; ln -s "$INFRA/build/.kubeconform-cache" "$R/build/"   # downloaded schemas
}

on_main() { git -C "$T/origin" "$@"; }
add() { mkdir -p "$R/$(dirname "$1")"; echo old >"$R/$1"; git -C "$R" add -A; git -C "$R" commit -q -m "add $1"; }
deliver() { run "$R/platform/render/stonekey.sh" deliver "$@"; echo "$output"; }
# A patch that adds one file, then back to a clean branch.
patch_adding() {
  add "$1"; git -C "$R" diff --binary HEAD~1 >"$PATCH"; git -C "$R" reset -q --hard HEAD~1
}
refused() {
  deliver copy "$PATCH"
  [ "$status" -ne 0 ] && [[ "$output" == *"not allowed"* ]] && [ "$(on_main rev-parse main)" = "$before" ]
}

@test "delivers every environment but production, and records where it came from" {
  yq -i '.network.allowFrom = ["acme/orders"]' "$R/tenant/example-service/.stonekey/example-api/values.yaml"
  deliver render "$R/tenant/example-service/.stonekey/example-api" "$PATCH"; [ "$status" -eq 0 ]
  git -C "$R" reset -q --hard   # the copy job has its own checkout
  deliver copy "$PATCH"; [ "$status" -eq 0 ]
  files="$(on_main ls-tree -r --name-only main clusters)"; echo "$files"
  for c in eks/development/eu-west/eks-dev-euw1 eks/beta/us-east/eks-beta-use1 rke2/acceptance/eu-central/rke2-acc-euc1; do
    grep -qx "clusters/$c/org/repo/example-api/workload.yaml" <<<"$files"
    grep -qx "clusters/$c/_cluster/tenants/org--repo/_tenant.yaml" <<<"$files"
    grep -qx "clusters/$c/_cluster/tenants/org--repo/example-api.yaml" <<<"$files"
  done
  grep -qx clusters/_hub/hub-other/tenants/org--repo/example-api/beta/eks-beta-use1.yaml <<<"$files"
  grep -qE "^clusters/eks/beta/us-east/_buckets/org-repo-assets-[0-9a-f]{8}.yaml$" <<<"$files"
  # Production is exactly as it was. gke only has production, and kind is not a real target.
  [ "$(grep /production/ <<<"$files" | sort)" = "$(printf '%s\n' "$prod/workload.yaml" "$prodrole" | sort)" ]
  [ "$(on_main show "main:$prodrole")" = old ]
  [ "$(on_main show "main:$prod/workload.yaml")" = old ]
  [ -z "$(grep -E 'clusters/(gke|kind)/' <<<"$files")" ]
  [ "$(on_main log -1 --format=%an main)" = stonekey-bot ]
  message="$(on_main log -1 --format=%B main)"
  grep -qx "Source: org/repo@abc123" <<<"$message"
  grep -qx "Checks: passed" <<<"$message"
}

@test "a service on a laptop's hub: with both commits, and a next one builds on it" {
  export PROVIDERS=kind; git -C "$R" rm -rq .; git -C "$R" commit -qm empty; git -C "$R" push -q origin main; git -C "$R" reset -q --hard HEAD~1
  machine() { rm -rf "$T/there"; git clone -q "$T/origin" "$T/there"; export DEPLOY_DIR="$T/there"; }   # each job has its own
  machine; deliver render "$R/tenant/example-service/.stonekey/example-api" "$PATCH"; [ "$status" -eq 0 ]; [ -s "$PATCH" ]
  ! grep -q '^warning: ' <<<"$output" || false
  machine; deliver copy "$PATCH"; [ "$status" -eq 0 ]
  files="$(on_main ls-tree -r --name-only main)"; ! grep -vE '^clusters/(kind|_hub/local-mgmt-1)/' <<<"$files" || false; ! grep '/production/' <<<"$files" || false
  info="$(on_main show "main:clusters/kind/acceptance/eu-central/local-acceptance-1/org/repo/example-api/RENDER_INFO")"
  [ "$(yq '.source.repository + " " + .source.commit' <<<"$info")" = "org/repo abc123" ]
  [[ "$(yq .platform.commit <<<"$info")" == "$(git -C "$R" rev-parse --short HEAD)"* ]] || false
  # The tenant's project takes it from there only.
  [ "$(on_main show main:clusters/_hub/local-mgmt-1/tenants/org--repo/_tenant.yaml | yq -N 'select(.kind == "AppProject") | .spec.sourceRepos[]' | sort -u)" = "https://github.com/$(yq .repository "$R/platform/inventory/platform.yaml")-deploy" ]
  count="$(on_main rev-list --count main)"; export SOURCE_SHA=def456
  machine; deliver render "$R/tenant/example-service/.stonekey/example-api" "$PATCH"; [ "$status" -eq 0 ]
  machine; deliver copy "$PATCH"; [ "$status" -eq 0 ]; [ "$(on_main rev-list --count main)" -eq $((count + 1)) ]
}

@test "a failed check, also in production, leaves nothing to copy" {
  # Only validate.sh catches this one, the renderer doesn't.
  yq -i '.affinity.nodeAfinity = {}' "$R/tenant/example-service/.stonekey/example-api/production/values.yaml"
  deliver render "$R/tenant/example-service/.stonekey/example-api" "$PATCH"
  [ "$status" -ne 0 ]
  grep -q nodeAfinity <<<"$output"
  [ ! -e "$PATCH" ]
}

@test "copy: refuses anything but the tenant's own files" {
  c=clusters/eks/development/eu-west/eks-dev-euw1
  for f in "$c/other/repo/api/workload.yaml" "$c/_cluster/tenants/other--repo/_tenant.yaml" "$c/_cluster/tenants/other--repo/api.yaml" "$c/org/repo/LOCK" \
           "$c/org/repo/api/LOCK" "$c/_cluster/tenants/org--repo.yaml" "$prod/RENDER_INFO" clusters/_hub/hub-other/tenants/other--repo/_tenant.yaml platform/x.yaml \
           "${prodrole/use1/new}" clusters/_hub/hub-other/tenants/other--repo/api/beta/eks-beta-use1.yaml \
           clusters/_hub/hub-other/tenants/other--repo/api/_owners.yaml; do
    echo "$f"; patch_adding "$f"; refused
    git -C "$R" checkout -q -f main
  done
  # The right place, but a symlink.
  mkdir -p "$R/$c/org/repo/api"; ln -s /etc/hosts "$R/$c/org/repo/api/workload.yaml"
  git -C "$R" add -A clusters; git -C "$R" diff --cached --binary >"$PATCH"; git -C "$R" reset -q --hard
  refused
}

# Argo CD applies these with full rights, so what the render step says is in them is checked again.
@test "copy: refuses a tenant's setup that isn't exactly what the platform makes" {
  owners='/.stonekey/example-api/ @amy\n* @lead @org/team\n'
  mkdir "$T/tenant"; cp -R "$R/tenant/example-service/.stonekey" "$T/tenant/"
  printf "$owners" >"$T/tenant/CODEOWNERS"; export PROVIDERS=kind
  yq -i '.network = {"allowFrom": ["acme/orders"], "allowTo": {"tenants": ["acme/pay"], "hosts": ["api.example.com"], "ranges": [{"cidr": "203.0.113.0/24", "port": 5432}]}}' \
    "$T/tenant/.stonekey/example-api/values.yaml"
  deliver render "$T/tenant/.stonekey/example-api" "$PATCH"; [ "$status" -eq 0 ]; cp "$PATCH" "$T/good"
  hub=clusters/_hub/local-mgmt-1/tenants/org--repo; c=clusters/kind/development/eu-west/local-dev-1/_cluster/tenants/org--repo
  forged() { # <file> <command that changes it on stdin>
    git -C "$R" reset -q --hard; git -C "$R" clean -fdq clusters; git -C "$R" apply --index "$T/good"
    sh -c "$2" <"$R/$1" >"$T/forged"; ! cmp -s "$T/forged" "$R/$1" || return 1
    cp "$T/forged" "$R/$1"; git -C "$R" add -A clusters; git -C "$R" diff --cached --binary >"$PATCH"; git -C "$R" reset -q --hard
    refused && grep -q "$1" <<<"$output"
  }
  admin='printf -- "---\napiVersion: rbac.authorization.k8s.io/v1\nkind: ClusterRoleBinding\nmetadata: { name: x }\nroleRef: { apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: cluster-admin }\n"'
  for f in "$hub/_tenant.yaml" "$hub/example-api/_owners.yaml" "$hub/example-api/development/local-dev-1.yaml" "$c/_tenant.yaml" "$c/example-api.yaml"; do
    echo "$f"; forged "$f" "cat; $admin"
  done
  forged "$hub/_tenant.yaml" "sed 's/clusterResourceWhitelist: \[\]/clusterResourceWhitelist: [{ group: \"*\", kind: \"*\" }]/'"   # the right kinds, too many rights
  forged "$hub/_tenant.yaml" "sed 's#secret/data/org--repo/#secret/data/#'"
  forged "$hub/example-api/development/local-dev-1.yaml" "sed 's/pods.eks.amazonaws.com/ec2.amazonaws.com/'"
  forged "$c/_tenant.yaml" "sed 's/enforce: restricted/enforce: privileged/'"
  forged "$c/example-api.yaml" "sed 's/app.kubernetes.io.instance: example-api/app.kubernetes.io\/instance: other/'"
  git -C "$R" reset -q --hard; git -C "$R" clean -fdq clusters
  cp "$T/good" "$PATCH"; deliver copy "$PATCH"; [ "$status" -eq 0 ]
  [ -z "$(ls -d "$(dirname "$R")"/setup.* 2>/dev/null)" ]
}
@test "copy: refuses a private address in a service's network rules" {
  export PROVIDERS=kind
  yq -i '.network.allowTo.ranges = [{"cidr": "203.0.113.0/24", "port": 443}]' "$R/tenant/example-service/.stonekey/example-api/values.yaml"
  deliver render "$R/tenant/example-service/.stonekey/example-api" "$PATCH"; [ "$status" -eq 0 ]; git -C "$R" reset -q --hard; git -C "$R" clean -fdq clusters
  sed -i.bak 's#203.0.113.0/24#169.254.169.254/32#' "$PATCH"
  refused; grep -q "includes private or reserved addresses" <<<"$output"
}

@test "copy: when the branch moves before the push, tries again on top of it" {
  patch_adding clusters/eks/development/eu-west/eks-dev-euw1/org/repo/api/workload.yaml
  # Someone else pushes while we make our first commit.
  git clone -q "$T/origin" "$T/other"
  git -C "$T/other" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m other
  cat >"$R/.git/hooks/pre-commit" <<EOF
#!/bin/sh
rm "\$0"
unset \$(git rev-parse --local-env-vars)
git -C "$T/other" push -q origin main
EOF
  chmod +x "$R/.git/hooks/pre-commit"
  deliver copy "$PATCH"; [ "$status" -eq 0 ]
  [ "$(on_main log --format=%s main | sed -n 2p)" = other ]
  [ "$(on_main rev-list --count main)" -eq 4 ]
}

@test "copy: nothing to do without changes" {
  : >"$PATCH"
  deliver copy "$PATCH"; [ "$status" -eq 0 ]
  [ "$(on_main rev-parse main)" = "$before" ]
}

@test "a locked environment is held, the rest is delivered, and the run fails at the end" {
  add clusters/eks/beta/LOCK; git -C "$R" push -q origin main
  deliver render "$R/tenant/example-service/.stonekey/example-api" "$PATCH"; [ "$status" -eq 0 ]
  git -C "$R" reset -q --hard
  deliver copy "$PATCH"; [ "$status" -eq 1 ]
  [[ "$output" == *"deployed org/repo@abc123"*"beta held: locked at clusters/eks/beta/LOCK (old)" ]] || false
  files="$(on_main ls-tree -r --name-only main clusters)"
  grep -q eks/development/eu-west/eks-dev-euw1/org/repo <<<"$files"
  [ -z "$(grep -E '/beta/.*(org/repo|org--repo)|org--repo/.*/beta/' <<<"$files")" ]
}

@test "copy: refuses what was locked since the render" {
  patch_adding clusters/eks/development/eu-west/eks-dev-euw1/org/repo/api/workload.yaml
  add clusters/eks/development/LOCK; git -C "$R" push -q origin main; before="$(on_main rev-parse main)"
  deliver copy "$PATCH"; [ "$status" -ne 0 ]
  [[ "$output" == *"locked since the render, at clusters/eks/development/LOCK (old)"* ]] || false
  [ "$(on_main rev-parse main)" = "$before" ]
}

# One line of `cosign download signature`, made on that kind of machine.
signature() { # <good|platform|bad> <github-hosted|self-hosted>
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout /dev/null -subj /CN=t \
    -addext "1.3.6.1.4.1.57264.1.11=ASN1:UTF8String:$2" -outform DER 2>/dev/null | base64 | tr -d '\n' |
    sed 's/.*/{"by":"'"$1"'","verificationMaterial":{"certificate":{"rawBytes":"&"}}}/'; echo
}

fake_cosign() {
  # Stands in for Cosign: "good" is from the tenant's repository, "platform" from ours. What it is asked is checked at the end.
  mkdir -p "$T/bin"; cat >"$T/bin/cosign" <<EOF
#!/usr/bin/env bash
if [ "\$1" = download ]; then [ -s "$T/signatures" ] || { echo "no signatures" >&2; exit 1; }; cat "$T/signatures"; exit; fi
echo "\$*" >>"$T/asked"
case "\$*" in *Made-Up/platform) grep -q '"by":"platform"' "\$3" ;; *) grep -q '"by":"good"' "\$3" ;; esac
EOF
  chmod +x "$T/bin/cosign"; PATH="$T/bin:$PATH"
  digest="sha256:$(printf 'a%.0s' $(seq 64))"
}

@test "images: reports one without our signature, made on GitHub's own machine" {
  fake_cosign; yq -i '.repository = "Made-Up/platform"' "$R/platform/inventory/platform.yaml"
  values="$R/tenant/example-service/.stonekey/example-api/values.yaml"
  warned() { # <text>, or nothing for no warning
    git -C "$R" reset -q; deliver render "$R/tenant/example-service/.stonekey/example-api" "$PATCH"; [ "$status" -eq 0 ] && [ -s "$PATCH" ] || return 1
    if [ -n "$1" ]; then grep -q "^warning: .* $1" <<<"$output"; else ! grep -q '^warning: ' <<<"$output"; fi
  }
  D="$digest" yq -i '.image.digest = strenv(D)' "$values"
  warned "has no signature"
  signature bad github-hosted >"$T/signatures"; warned "is not signed by"
  signature good self-hosted >"$T/signatures"; warned "is not signed by"
  # Two signatures that are each half right don't add up to one.
  { signature good self-hosted; signature bad github-hosted; } >"$T/signatures"; warned "is not signed by"
  { signature bad self-hosted; signature good github-hosted; } >"$T/signatures"; warned ""
  signature platform self-hosted >"$T/signatures"; warned "is not signed by"
  signature platform github-hosted >"$T/signatures"; warned ""
  want="--digest ${digest#*:} --digestAlg sha256 --certificate-oidc-issuer https://token.actions.githubusercontent.com --certificate-identity https://github.com/Made-Up/platform/.github/workflows/build.yml@refs/heads/main --certificate-github-workflow-repository Org/Repo"
  [ "$(sed 's/.*--type [^ ]* //' "$T/asked" | sort -u)" = "$(printf '%s\n' "${want/Org\/Repo/Made-Up/platform}" "$want" | sort)" ]
}

# --- production ---

us=clusters/eks/production/us-east/eks-prod-use1/org/repo/example-api
eu=clusters/rke2/production/eu-central/rke2-prod-euc1/org/repo/example-api
gke=clusters/gke/production/eu-central/gke-prod-euc1/org/repo/example-api

# A signed version that is delivered everywhere but production, and an Argo CD that has the newest commit.
ready() {
  fake_cosign; signature good github-hosted >"$T/signatures"
  D="$digest" yq -i '.image.digest = strenv(D)' "$R/tenant/example-service/.stonekey/example-api/values.yaml"
  deliver render "$R/tenant/example-service/.stonekey/example-api" "$PATCH"; [ "$status" -eq 0 ]
  git -C "$R" reset -q --hard; git -C "$R" clean -fdq clusters
  deliver copy "$PATCH"; [ "$status" -eq 0 ]
  # One line per application: component, cluster, service, sync, health. @ is the newest commit.
  {
    echo "hub-tenant hub - Synced Healthy @"
    for c in rke2-acc-euc1 eks-prod-use1 gke-prod-euc1 rke2-prod-euc1; do
      echo "tenant $c - Synced Healthy @"; for k in service claims; do echo "$k $c example-api Synced Healthy @"; done
    done
  } >"$T/argo"
  cat >"$T/bin/kubectl" <<EOF
#!/usr/bin/env bash
[ -s "$T/argo" ] || exit 1
git -C "$T/origin" log -1 --format=%s main >>"$T/asked-argo"
sed "s/@/\$(git -C "$T/origin" rev-parse main)/" "$T/argo" | awk 'BEGIN { print "{\\"items\\":[" }
  { printf "%s{\\"metadata\\":{\\"labels\\":{\\"stonekey.xyz/component\\":\\"%s\\",\\"stonekey.xyz/cluster\\":\\"%s\\"%s}},\\"status\\":{\\"sync\\":{\\"status\\":\\"%s\\",\\"revision\\":\\"%s\\"},\\"health\\":{\\"status\\":\\"%s\\"}}}\\n",
    (NR > 1 ? "," : ""), \$1, \$2, (\$3 == "-" ? "" : ",\\"stonekey.xyz/service\\":\\"" \$3 "\\""), \$4, \$6, \$5 } END { print "]}" }'
EOF
  chmod +x "$T/bin/kubectl"; export HEALTHY_TIMEOUT=0 HEALTHY_EVERY=1
}
argo() { sed -i.bak "$1" "$T/argo"; }
in_production() { on_main log --reverse --format=%s main | sed -n 's/.* to production in //p' | xargs; }

@test "production: one region after another, each only when Argo CD is happy" {
  ready; [ -z "$(in_production)" ]; [ "$(on_main show "main:$us/workload.yaml")" = old ]
  deliver rollout "$PATCH"; [ "$status" -eq 0 ]
  [ "$(in_production)" = "us-east eu-central" ]
  # What was out each time it asked: acceptance first, then after each region.
  [ "$(cat "$T/asked-argo")" = "$(printf 'chore: deploy org/repo%s\n' "" " to production in us-east" " to production in eu-central")" ]
  for d in "$us" "$eu" "$gke"; do on_main show "main:$d/workload.yaml" | grep -q "$digest"; done
  # A hub with only production clusters waited too, and the first region brought nothing of the second.
  first="$(on_main log --format=%H --grep='production in us-east' main)"; files="$(on_main show --format= --name-only "$first")"
  ! grep -qvE '/production/us-east/|/production/eks-prod-use1.yaml$|/_hub/hub-production/tenants/org--repo/_tenant.yaml$' <<<"$files" || false
  on_main show main:clusters/_hub/hub-production/tenants/org--repo/_tenant.yaml >/dev/null
  deliver rollout "$PATCH"; [ "$status" -ne 0 ]; grep -q "run the delivery again" <<<"$output"   # never twice
}

@test "production: doesn't start until acceptance is healthy, on this commit" {
  ready; cp "$T/argo" "$T/fine"
  not_yet() { # <change to what Argo CD says> <the reason>
    cp "$T/fine" "$T/argo"; argo "$1"; deliver rollout "$PATCH"
    [ "$status" -ne 0 ] && grep -q "acceptance is not healthy ($2" <<<"$output" && [ -z "$(in_production)" ]
  }
  not_yet '/^service rke2-acc/s/Healthy/Progressing/' "example-api on rke2-acc-euc1: Synced, Progressing"
  not_yet '/^claims rke2-acc/s/Synced/OutOfSync/' "the claims of example-api on rke2-acc-euc1: OutOfSync"
  not_yet '/^tenant rke2-acc/s/Healthy/Degraded/' "its setup on rke2-acc-euc1: Synced, Degraded"
  not_yet '/^hub-tenant/s/Healthy/Degraded/' "its setup on the hub: Synced, Degraded"
  not_yet '/^service rke2-acc/d' "example-api on rke2-acc-euc1: not in Argo CD"
  not_yet "/^service rke2-acc/s/@/$before/" "example-api on rke2-acc-euc1: still on an older commit"
  not_yet 'd' "no answer from Argo CD"
}

@test "production: stops at the first region that isn't healthy" {
  ready; argo '/^service eks-prod/s/Healthy/Degraded/'
  deliver rollout "$PATCH"; [ "$status" -ne 0 ]
  grep -q "stopped: production/us-east is not healthy (example-api on eks-prod-use1: Synced, Degraded)" <<<"$output"
  [ "$(in_production)" = us-east ]
}

@test "production: refuses an image we didn't build, while the rest is delivered" {
  fake_cosign; signature bad github-hosted >"$T/signatures"
  deliver render "$R/tenant/example-service/.stonekey/example-api" "$PATCH"; [ "$status" -eq 0 ]
  [ -s "$PATCH" ]; [ ! -e "$PATCH.us-east" ]; [ ! -e "$PATCH.eu-central" ]
  deliver rollout "$PATCH"; [ "$status" -ne 0 ]; grep -q "production refused: .* is not signed by" <<<"$output"
  [ "$(on_main rev-parse main)" = "$before" ]
}

@test "production: a lock holds all of it, and the rest is delivered" {
  mkdir -p "$R/clusters/eks/production"; echo "ask Dana" >"$R/clusters/eks/production/LOCK"
  git -C "$R" add -A; git -C "$R" commit -q -m lock; git -C "$R" push -q origin main
  ready
  deliver rollout "$PATCH"; [ "$status" -ne 0 ]; grep -q "^production held: .*ask Dana" <<<"$output"; [ -z "$(in_production)" ]
}

# A bucket's file is outside the tenant's folder, and its labels decide who gets in.
bucket() { # <file name> <tenant> [claim]
  mkdir -p "$R/$buckets"
  printf 'apiVersion: platform.stonekey.xyz/v1alpha1\nkind: StoredBucket\nmetadata: { name: %s, namespace: stonekey-buckets, labels: { stonekey.xyz/tenant: %s, stonekey.xyz/logical-name: %s } }\nspec: {}\n' "$1" "$2" "${3:-assets}" >"$R/$buckets/$1.yaml"
}
@test "copy: a tenant's bucket is accepted, and nobody can take, change or delete another's" {
  buckets=clusters/eks/development/eu-west/_buckets
  . "$INFRA/platform/render/shared.sh"
  mine="$(bucket_id eks development eu-west org--repo assets)"; theirs="$(bucket_id eks development eu-west other--repo assets)"
  bucket "$theirs" other--repo; git -C "$R" add -A; git -C "$R" commit -q -m theirs; git -C "$R" push -q origin main; before="$(on_main rev-parse main)"
  forge() { git -C "$R" add -A clusters; git -C "$R" diff --cached --binary >"$PATCH"; git -C "$R" reset -q --hard; }
  no() { forge; refused; git -C "$R" reset -q --hard; [[ "$output" == *"$1"* ]] || false; }
  bucket "$theirs" org--repo; no "another tenant"                             # take it over
  bucket "$theirs" other--repo renamed; no "another tenant"                   # change it
  rm "$R/$buckets/$theirs.yaml"; no "another tenant"                          # delete it
  bucket finance-reports org--repo; no "not its bucket"                       # claim one that exists in the cloud
  bucket "$theirs-2" org--repo; no "not its bucket"
  bucket "$mine" org--repo; sed -i.bak "s/name: $mine,/name: $theirs,/" "$R/$buckets/$mine.yaml"; rm "$R/$buckets/$mine.yaml.bak"; no "not its bucket"   # its file, another's name in it
  bucket "$mine" org--repo; { echo ---; cat "$R/$buckets/$theirs.yaml"; } >>"$R/$buckets/$mine.yaml"; no "not its bucket"   # hide one in ours
  bucket "$mine" org--repo; forge; deliver copy "$PATCH"; [ "$status" -eq 0 ]
  on_main cat-file -e "main:$buckets/$mine.yaml"
}

@test "production: a region's patch can't touch anything else" {
  ready; now="$(on_main rev-parse main)"
  for f in "$eu/workload.yaml" clusters/eks/development/eu-west/eks-dev-euw1/org/repo/example-api/new.yaml \
           clusters/_hub/hub-other/tenants/org--repo/_tenant.yaml clusters/eks/production/us-east/other/org/repo/example-api/workload.yaml; do
    git -C "$R" checkout -q -f --detach "$now"
    mkdir -p "$R/$(dirname "$f")"; echo x >"$R/$f"; git -C "$R" add -A clusters
    git -C "$R" diff --cached --binary >"$PATCH.us-east"; git -C "$R" reset -q --hard
    deliver rollout "$PATCH"; [ "$status" -ne 0 ]; grep -q "not allowed" <<<"$output"; [ "$(on_main rev-parse main)" = "$now" ]
  done
}

@test "deliver: a workflow with a key or a signature restores no cache, as another job could have filled it" {
  cd "$BATS_TEST_DIRNAME/../../.."; found=0
  for w in .github/workflows/*.yml; do
    grep -qE 'id-token: write|secrets\.[A-Z]' "$w" || continue
    found=$((found + 1))
    bad="$(yq '[.jobs[].steps[] | select((.uses // "" | test("^jdx/mise-action@")) and .with.cache != false or (.uses // "" | test("^actions/cache")))] | length' "$w")"
    [ "$bad" = 0 ] || { echo "$w: $bad steps use a cache. Say cache: false"; false; }
  done
  [ "$found" -ge 2 ]
}
