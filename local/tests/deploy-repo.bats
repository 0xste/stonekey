#!/usr/bin/env bats
# local/scripts/deploy-repo.sh, with a stand-in for gh.

setup() {
  T="$BATS_TEST_TMPDIR"; export T; mkdir "$T/bin"; export PATH="$T/bin:$PATH"
  P=acme/platform
  cat >"$T/bin/gh" <<'G'
#!/usr/bin/env bash
echo "$*" >>"$T/calls"
case "$*" in
  "repo view"*-deploy*) [ -n "${THERE:-}" ] ;;
  "repo view --json nameWithOwner"*) echo acme/platform ;;
  "repo view"*) echo public ;;
  *"--input -"*) echo "$4 $(cat)" >>"$T/sent" ;;
  *rulesets*) [ -z "${THERE:-}" ] || printf '7\thistory stays\n8\tonly the bot pushes\n9\tno other branches\n10\tno tags\n' ;;
  *branch-policies*) [ -z "${THERE:-}" ] || echo main ;;
  *"/keys --jq"*) [ -z "${THERE:-}" ] || printf '11\tstonekey bot\n12\tsomeone else\n' ;;
  "secret set"*) [ -z "${REFUSE:-}" ] || exit 1; cat >"$T/key" ;;
esac
G
  chmod +x "$T/bin/gh"
}
# With only what a Mac has: `make` calls this without the repository's own tools.
make_it() { PATH="$T/bin:/usr/bin:/bin" run "$BATS_TEST_DIRNAME/../scripts/deploy-repo.sh"; echo "$output"; }

@test "deploy repo: only the bot pushes, and its key goes to the environment that is for main only" {
  make_it; [ "$status" -eq 0 ]
  grep -q "^repo create $P-deploy --public --hash-algorithm sha1 " "$T/calls"
  grep -q '"type":"update".*"bypass_actors":\[{"actor_id":null,"actor_type":"DeployKey","bypass_mode":"always"},{"actor_id":5,"actor_type":"RepositoryRole","bypass_mode":"pull_request"}\]' "$T/sent"
  grep -q '"type":"deletion"},{"type":"non_fast_forward"},{"type":"required_linear_history"}\],"bypass_actors":\[\]' "$T/sent"
  # And with that key nothing but main.
  for t in branch tag; do grep -q '"target":"'$t'".*"include":\["~ALL"\].*"type":"creation"' "$T/sent"; done
  grep -q '"pull_request_creation_policy":"collaborators_only"' "$T/sent"
  grep -qx "repos/$P-deploy/actions/permissions {\"enabled\":false}" "$T/sent"
  grep -qx "repos/$P/environments/deploy/deployment-branch-policies {\"name\":\"main\"}" "$T/sent"
  grep -qx "secret set STONEKEY_DEPLOY_KEY --repo $P --env deploy" "$T/calls"
  # The key is shown nowhere, and not left behind.
  grep -q 'BEGIN OPENSSH' "$T/key"; [[ "$output" != *PRIVATE* ]] || false; ! grep -q PRIVATE "$T/calls" || false
  [ ! -e "$(sed -n 's/^repo deploy-key add \([^ ]*\) .*/\1/p' "$T/calls")" ]
}

@test "deploy repo: again replaces the key and the rules, and makes nothing twice" {
  THERE=1 make_it; [ "$status" -eq 0 ]
  ! grep -qE '^repo create|-X POST' "$T/calls" || false
  grep -q "^api -X PUT repos/$P-deploy/rulesets/7 " "$T/calls"; grep -q "^api -X PUT repos/$P-deploy/rulesets/8 " "$T/calls"
  [ "$(grep -c '^api -X DELETE' "$T/calls")" -eq 1 ]; tail -1 "$T/calls" | grep -qx "api -X DELETE repos/$P-deploy/keys/11"
}

@test "deploy repo: the old key stays until the new one is in place" {
  THERE=1 REFUSE=1 make_it; [ "$status" -ne 0 ]; ! grep -q DELETE "$T/calls" || false
}
