#!/usr/bin/env bats
# platform/render/deliver.sh with the real chart, inventory and example service, against a scratch
# copy of this repo and its own "origin".

setup() {
  INFRA="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
  T="$BATS_TEST_TMPDIR"; R="$T/repo"; PATCH="$T/patch"
  export REPOSITORY="Org/Repo" REPOSITORY_ID=42 SOURCE_SHA=abc123
  mkdir -p "$R/deploy/clusters" "$INFRA/build/.kubeconform-cache"
  cp -R "$INFRA/platform" "$INFRA/tenant" "$INFRA/local" "$INFRA/.gitleaks.toml" "$INFRA/.gitignore" "$R/"
  touch "$R/deploy/clusters/.gitkeep"
  git init -q --bare -b main "$T/origin"
  git -C "$R" init -q -b main
  git -C "$R" config user.name t; git -C "$R" config user.email t@example.com
  git -C "$R" remote add origin "$T/origin"
  # Already running in production: a delivery must leave it alone.
  prod=deploy/clusters/eks/production/us-east/eks-prod-use1/org/repo/example-api
  prodrole=deploy/clusters/eks/_hub/tenants/org--repo/example-api/production/eks-prod-use1.yaml
  add "$prod/workload.yaml"; add "$prodrole"
  git -C "$R" push -q origin main
  before="$(on_main rev-parse main)"
  mkdir "$R/build"; ln -s "$INFRA/build/.kubeconform-cache" "$R/build/"   # downloaded schemas
}

on_main() { git -C "$T/origin" "$@"; }
add() { mkdir -p "$R/$(dirname "$1")"; echo old >"$R/$1"; git -C "$R" add -A; git -C "$R" commit -q -m "add $1"; }
deliver() { run "$R/platform/render/deliver.sh" "$@"; echo "$output"; }
# A patch that adds one file, then back to a clean main.
patch_adding() {
  add "$1"; git -C "$R" diff --binary HEAD~1 >"$PATCH"; git -C "$R" reset -q --hard HEAD~1
}
refused() {
  deliver copy "$PATCH"
  [ "$status" -ne 0 ] && [[ "$output" == *"not allowed"* ]] && [ "$(on_main rev-parse main)" = "$before" ]
}

@test "delivers every environment but production, and records where it came from" {
  yq -i '.network.allowFrom = ["acme/orders"]' "$R/tenant/example-service/deploy/base/values.yaml"
  deliver render "$R/tenant/example-service" "$PATCH"; [ "$status" -eq 0 ]
  git -C "$R" reset -q --hard   # the copy job has its own checkout
  deliver copy "$PATCH"; [ "$status" -eq 0 ]
  files="$(on_main ls-tree -r --name-only main deploy)"; echo "$files"
  for c in eks/development/eu-west/eks-dev-euw1 eks/beta/us-east/eks-beta-use1 rke2/acceptance/eu-central/rke2-acc-euc1; do
    grep -qx "deploy/clusters/$c/org/repo/example-api/workload.yaml" <<<"$files"
    grep -qx "deploy/clusters/$c/_cluster/tenants/org--repo/_tenant.yaml" <<<"$files"
    grep -qx "deploy/clusters/$c/_cluster/tenants/org--repo/example-api.yaml" <<<"$files"
  done
  grep -qx deploy/clusters/eks/_hub/tenants/org--repo/example-api/beta/eks-beta-use1.yaml <<<"$files"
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

@test "a failed check, also in production, leaves nothing to copy" {
  # Only validate.sh catches this one, the renderer doesn't.
  yq -i '.affinity.nodeAfinity = {}' "$R/tenant/example-service/deploy/env/production/values.yaml"
  deliver render "$R/tenant/example-service" "$PATCH"
  [ "$status" -ne 0 ]
  grep -q nodeAfinity <<<"$output"
  [ ! -e "$PATCH" ]
}

@test "copy: refuses anything but the tenant's own files" {
  c=deploy/clusters/eks/development/eu-west/eks-dev-euw1
  for f in "$c/other/repo/api/workload.yaml" "$c/_cluster/tenants/other--repo/_tenant.yaml" "$c/_cluster/tenants/other--repo/api.yaml" "$c/org/repo/LOCK" \
           "$c/org/repo/api/LOCK" "$c/_cluster/tenants/org--repo.yaml" "$prod/RENDER_INFO" deploy/clusters/eks/_hub/tenants/other--repo/_tenant.yaml platform/x.yaml \
           "${prodrole/use1/new}" deploy/clusters/eks/_hub/tenants/other--repo/api/beta/eks-beta-use1.yaml \
           deploy/clusters/eks/_hub/tenants/other--repo/api/_owners.yaml; do
    echo "$f"; patch_adding "$f"; refused
    git -C "$R" checkout -q -f main
  done
  # The right place, but a symlink.
  mkdir -p "$R/$c/org/repo/api"; ln -s /etc/hosts "$R/$c/org/repo/api/workload.yaml"
  git -C "$R" add -A deploy; git -C "$R" diff --cached --binary >"$PATCH"; git -C "$R" reset -q --hard
  refused
}

@test "copy: when main moves before the push, tries again on top of it" {
  patch_adding deploy/clusters/eks/development/eu-west/eks-dev-euw1/org/repo/api/workload.yaml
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
  add deploy/clusters/eks/beta/LOCK; git -C "$R" push -q origin main
  deliver render "$R/tenant/example-service" "$PATCH"; [ "$status" -eq 0 ]
  git -C "$R" reset -q --hard
  deliver copy "$PATCH"; [ "$status" -eq 1 ]
  [[ "$output" == *"deployed org/repo@abc123"*"beta held: locked at clusters/eks/beta/LOCK (old)" ]]
  files="$(on_main ls-tree -r --name-only main deploy)"
  grep -q eks/development/eu-west/eks-dev-euw1/org/repo <<<"$files"
  [ -z "$(grep -E '/beta/.*(org/repo|org--repo)|org--repo/.*/beta/' <<<"$files")" ]
}

@test "copy: refuses what was locked since the render" {
  patch_adding deploy/clusters/eks/development/eu-west/eks-dev-euw1/org/repo/api/workload.yaml
  add deploy/clusters/eks/development/LOCK; git -C "$R" push -q origin main; before="$(on_main rev-parse main)"
  deliver copy "$PATCH"; [ "$status" -ne 0 ]
  [[ "$output" == *"locked since the render, at clusters/eks/development/LOCK (old)"* ]]
  [ "$(on_main rev-parse main)" = "$before" ]
}

# One line of `cosign download signature`, made on that kind of machine.
signature() { # <good|bad> <github-hosted|self-hosted>
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout /dev/null -subj /CN=t \
    -addext "1.3.6.1.4.1.57264.1.11=ASN1:UTF8String:$2" -outform DER 2>/dev/null | base64 | tr -d '\n' |
    sed 's/.*/{"by":"'"$1"'","verificationMaterial":{"certificate":{"rawBytes":"&"}}}/'; echo
}

@test "images: reports one without a digest or our signature, made on GitHub's own machine" {
  digest="sha256:$(printf 'a%.0s' $(seq 64))"
  # Stands in for Cosign: "good" verifies. What it is asked is checked at the end.
  mkdir "$T/bin"; cat >"$T/bin/cosign" <<EOF
#!/usr/bin/env bash
if [ "\$1" = download ]; then [ -s "$T/signatures" ] || { echo "no signatures" >&2; exit 1; }; cat "$T/signatures"; exit; fi
echo "\$*" >>"$T/asked"; grep -q '"by":"good"' "\$3"
EOF
  chmod +x "$T/bin/cosign"; PATH="$T/bin:$PATH"
  values="$R/tenant/example-service/deploy/base/values.yaml"
  warned() { # <text>, or nothing for no warning
    git -C "$R" reset -q; deliver render "$R/tenant/example-service" "$PATCH"; [ "$status" -eq 0 ] && [ -s "$PATCH" ] || return 1
    if [ -n "$1" ]; then grep -q "^warning: .* $1" <<<"$output"; else ! grep -q '^warning: ' <<<"$output"; fi
  }
  warned "has no digest"
  D="$digest" yq -i '.image.digest = strenv(D)' "$values"
  warned "has no signature"
  signature bad github-hosted >"$T/signatures"; warned "is not signed by"
  signature good self-hosted >"$T/signatures"; warned "is not signed by"
  # Two signatures that are each half right don't add up to one.
  { signature good self-hosted; signature bad github-hosted; } >"$T/signatures"; warned "is not signed by"
  { signature bad self-hosted; signature good github-hosted; } >"$T/signatures"; warned ""
  want="--digest ${digest#*:} --digestAlg sha256 --certificate-oidc-issuer https://token.actions.githubusercontent.com --certificate-identity https://github.com/0xste/stonekey/.github/workflows/build.yml@refs/heads/main --certificate-github-workflow-repository Org/Repo"
  [ "$(sed 's/.*--type [^ ]* //' "$T/asked" | sort -u)" = "$want" ]
}
