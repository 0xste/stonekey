#!/usr/bin/env bats
# platform/render/tenants.sh: services in repositories of their own. gh is a stand-in here.

setup() {
  INFRA="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"; T="$BATS_TEST_TMPDIR"
  export APP=stonekey-app REPOSITORY=acme/shop REPOSITORY_ID=7 SHA=abc MAIN=false RUN_URL=https://example.com/run
  mkdir -p "$T/bin" "$T/repo"; export PATH="$T/bin:$PATH" T
  # It answers from files, through the same --jq filter: those here mean the same to yq.
  cat >"$T/bin/gh" <<'EOF'
#!/usr/bin/env bash
filter=.; url=""
for ((i = 1; i <= $#; i++)); do case "${!i}" in --jq) j=$((i + 1)); filter="${!j}" ;; repos/*|installation/*) url="${!i}" ;; esac; done
[[ "$*" != *head_sha=* ]] || { printf '%s\n' "$@" >"$T/sent"; exit 0; }
file="$T/$(sed 's/?.*//; s#/#_#g' <<<"$url").json"
[ -f "$file" ] || { echo "no answer for $url" >&2; exit 1; }
yq -p json -oy -r "$filter" "$file"
EOF
  chmod +x "$T/bin/gh"
  cp -R "$INFRA/tenant/example-service/." "$T/repo/"
}
tenants() { run "$INFRA/platform/render/tenants.sh" "$@"; echo "$output"; }

@test "find: the newest commit of every branch, once, unless we answered it" {
  echo '{"repositories":[{"full_name":"acme/shop","id":7,"default_branch":"main","archived":false,"private":false},{"full_name":"acme/old","id":8,"default_branch":"main","archived":true,"private":false}]}' >"$T/installation_repositories.json"
  echo '[{"name":"a-copy","commit":{"sha":"111"}},{"name":"fix","commit":{"sha":"222"}},{"name":"main","commit":{"sha":"111"}},{"name":"seen","commit":{"sha":"333"}}]' >"$T/repos_acme_shop_branches.json"
  echo '{"check_runs":[]}' >"$T/repos_acme_shop_commits_111_check-runs.json"
  echo '{"check_runs":[{"name":"stonekey","app":{"slug":"github-actions"}}]}' >"$T/repos_acme_shop_commits_222_check-runs.json"   # the tenant's own
  echo '{"check_runs":[{"name":"stonekey","app":{"slug":"stonekey-app"}}]}' >"$T/repos_acme_shop_commits_333_check-runs.json"
  tenants find; [ "$status" -eq 0 ]
  [ "$output" = '[{"repository":"acme/shop","id":"7","sha":"111","main":true},{"repository":"acme/shop","id":"7","sha":"222","main":false}]' ]
}

@test "find: the default branch is done once it is delivered, not when it was only checked" {
  echo '{"repositories":[{"full_name":"acme/shop","id":7,"default_branch":"main","archived":false,"private":false}]}' >"$T/installation_repositories.json"
  echo '[{"name":"main","commit":{"sha":"111"}}]' >"$T/repos_acme_shop_branches.json"
  answered() { echo '{"check_runs":[{"name":"'"$1"'","app":{"slug":"stonekey-app"}}]}' >"$T/repos_acme_shop_commits_111_check-runs.json"; tenants find; }
  answered stonekey; [[ "$output" == *'"sha":"111","main":true'* ]] || false
  answered "stonekey deploy"; [ "$output" = "[]" ]
  AGAIN=true tenants find; [[ "$output" == *'"sha":"111","main":true'* ]] || false
}

@test "find: a repository with many branches doesn't hold up another's delivery" {
  echo '{"repositories":[{"full_name":"acme/busy","id":6,"default_branch":"main","archived":false,"private":false},{"full_name":"acme/shop","id":7,"default_branch":"main","archived":false,"private":false}]}' >"$T/installation_repositories.json"
  for i in $(seq 60); do
    echo '{"check_runs":[]}' >"$T/repos_acme_busy_commits_b${i}_check-runs.json"; echo '{"name":"branch-'"$i"'","commit":{"sha":"b'"$i"'"}}'
  done | paste -sd, - | sed 's/.*/[&]/' >"$T/repos_acme_busy_branches.json"
  echo '[{"name":"main","commit":{"sha":"111"}}]' >"$T/repos_acme_shop_branches.json"
  echo '{"check_runs":[]}' >"$T/repos_acme_shop_commits_111_check-runs.json"
  tenants find; [ "$(yq -p json -oy length <<<"$output")" -eq 50 ]; [[ "$output" == '[{"repository":"acme/shop","id":"7","sha":"111","main":true},'* ]] || false
}

@test "find: a private repository is checked only if the platform's repository is private too" {
  echo '{"repositories":[{"full_name":"acme/shop","id":7,"default_branch":"main","archived":false,"private":true}]}' >"$T/installation_repositories.json"
  echo '[{"name":"main","commit":{"sha":"111"}}]' >"$T/repos_acme_shop_branches.json"
  echo '{"check_runs":[]}' >"$T/repos_acme_shop_commits_111_check-runs.json"
  tenants find; [ "$status" -eq 0 ]; [ "$output" = "[]" ]
  PLATFORM_PRIVATE=false tenants find; [ "$output" = "[]" ]
  PLATFORM_PRIVATE=true tenants find; [[ "$output" == *acme/shop* ]] || false
}

@test "find: the platform's own repository is no tenant" {
  own="$(yq .repository "$INFRA/platform/inventory/platform.yaml")"
  echo '{"repositories":[{"full_name":"'"$own"'","id":7,"default_branch":"main","archived":false,"private":false}]}' >"$T/installation_repositories.json"
  AGAIN=true tenants find; [ "$status" -eq 0 ]; [ "$output" = "[]" ]
}

@test "find: nothing new is an empty list" {
  echo '{"repositories":[]}' >"$T/installation_repositories.json"
  tenants find; [ "$status" -eq 0 ]; [ "$output" = "[]" ]
}

@test "find: fails when GitHub doesn't answer, rather than find nothing" {
  tenants find; [ "$status" -ne 0 ]
  echo '{"repositories":[{"full_name":"acme/shop","id":7,"default_branch":"main","archived":false,"private":false}]}' >"$T/installation_repositories.json"
  tenants find; [ "$status" -ne 0 ]
}

@test "check: a good repository passes, a bad value says why" {
  tenants check "$T/repo" "$T/out"; [ "$status" -eq 0 ]
  # Which chart it got, for each environment, and nothing else.
  cat "$T/out"; [ "$(head -1 "$T/out")" = success ]; ! tail -n +2 "$T/out" | grep -vE '^example-api, [a-z]+: chart workload [0-9.]+, platform [0-9a-f]+([+]dirty)?$' || false
  grep -q '^example-api, production: chart' "$T/out"
  yq -i '.podSecurityContext.runAsUser = 0' "$T/repo/.stonekey/example-api/values.yaml"
  tenants check "$T/repo" "$T/out"; [ "$status" -eq 0 ]
  cat "$T/out"; [ "$(head -1 "$T/out")" = failure ]
  grep -qi root "$T/out"
}

@test "check: the default branch also gets what to deliver, for all of its services or none" {
  git init -q --bare "$T/origin"; git init -q "$T/deploy"; git -C "$T/deploy" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m start
  export DEPLOY_DIR="$T/deploy" PROVIDERS=kind SOURCE_SHA=abc
  cp -R "$T/repo/.stonekey/example-api" "$T/repo/.stonekey/second"; rm -rf "$T"/repo/.stonekey/second/{claims,acceptance/claims}
  yq -i 'del(.envFrom)' "$T/repo/.stonekey/second/values.yaml"
  tenants check "$T/repo" "$T/out" "$T/patch"; cat "$T/out"; [ "$(head -1 "$T/out")" = success ]
  # Only what is delivered, so not production.
  grep -q '^second, acceptance: ' "$T/out"; ! grep -q ', production: ' "$T/out" || false; grep -q '^production: checked, but not delivered' "$T/out"; ! grep -q 'still running' "$T/out" || false
  for s in example-api second; do grep -q "^+++ b/.*/local-acceptance-1/acme/shop/$s/workload.yaml" "$T/patch"; done
  # Held by a lock: the answer says so, and the rest still goes.
  git -C "$T/deploy" reset -q --hard; mkdir -p "$T/deploy/clusters/kind/development/eu-west/local-dev-1/acme/shop/second"
  (cd "$T/deploy/clusters/kind/development"; echo old >eu-west/local-dev-1/acme/shop/second/workload.yaml; echo "ask Dana" >LOCK)
  tenants check "$T/repo" "$T/out" "$T/patch"; cat "$T/out"; [ "$(head -1 "$T/out")" = failure ]; grep -q "ask Dana" "$T/out"
  grep -q "^+++ b/.*/local-acceptance-1/" "$T/patch"
  # Gone from the repository, but it still runs: the answer names it.
  git -C "$T/deploy" reset -q --hard; rm -rf "$T/deploy/clusters"; old="$T/deploy/clusters/kind/acceptance/eu-central/local-acceptance-1/acme/shop/old"
  mkdir -p "$old"; echo old >"$old/RENDER_INFO"; git -C "$T/deploy" add -A; git -C "$T/deploy" -c user.name=t -c user.email=t@example.com commit -qm old
  tenants check "$T/repo" "$T/out" "$T/patch"; cat "$T/out"; [ "$(sed -n '1p;2p' "$T/out")" = $'success\nstill running, but no longer in this repository: old. Ask the platform to remove it' ]
  MAIN=true tenants answer "$T/out"; grep -q '=Delivered, but something that is not asked for any more still runs' "$T/sent"
  git -C "$T/deploy" reset -q --hard
  yq -i '.podSecurityContext.runAsUser = 0' "$T/repo/.stonekey/second/values.yaml"
  tenants check "$T/repo" "$T/out" "$T/patch"; [ "$(head -1 "$T/out")" = failure ]; [ ! -e "$T/patch" ]
}

@test "check: no service, or a link to a file outside the repository, fails" {
  mv "$T/repo/CODEOWNERS" "$T/real"; ln -s "$T/real" "$T/repo/CODEOWNERS"
  tenants check "$T/repo" "$T/out"; cat "$T/out"
  [ "$(head -1 "$T/out")" = failure ]; grep -q symlinks "$T/out"
  rm "$T/repo/CODEOWNERS"; ln -s "$T/real" "$T/repo/.stonekey/example-api/production/more.yaml"; tenants check "$T/repo" "$T/out"; grep -q symlinks "$T/out"
  rm -r "$T/repo/.stonekey"; ln -s "$INFRA/tenant/example-service/.stonekey" "$T/repo/.stonekey"; tenants check "$T/repo" "$T/out"; grep -q symlinks "$T/out"
  rm "$T/repo/.stonekey"
  tenants check "$T/repo" "$T/out"
  [ "$(head -1 "$T/out")" = failure ]; grep -q "no service in this repository" "$T/out"
}

@test "answer: says it on the commit, and shows what a tenant wrote as plain text" {
  printf 'failure\n# not a heading\n' >"$T/out"
  tenants answer "$T/out"; [ "$status" -eq 0 ]
  cat "$T/sent"; grep -qx repos/acme/shop/check-runs "$T/sent"; grep -qx head_sha=abc "$T/sent"; grep -qx conclusion=failure "$T/sent"
  grep -q '=    # not a heading$' "$T/sent"
  grep -qx name=stonekey "$T/sent"
  printf 'success\n' >"$T/out"; MAIN=true tenants answer "$T/out"; grep -qx "name=stonekey deploy" "$T/sent"; grep -q '=Delivered' "$T/sent"
  echo nonsense >"$T/out"; tenants answer "$T/out"; [ "$status" -ne 0 ]
}
