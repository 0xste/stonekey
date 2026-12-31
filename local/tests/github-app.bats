#!/usr/bin/env bats
# local/scripts/github-app.py, with a stand-in for gh. GitHub's own page isn't tried.

setup() {
  T="$BATS_TEST_TMPDIR"; export T BROWSER=true; mkdir "$T/bin"; export PATH="$T/bin:$PATH"
  cat >"$T/bin/gh" <<'G'
#!/usr/bin/env bash
echo "$*" >>"$T/calls"
case "$1 $2" in
  "repo view") echo "{\"nameWithOwner\":\"acme/platform\",\"owner\":{\"login\":\"acme\"},\"isInOrganization\":${ORG:-false},\"url\":\"https://github.com/acme/platform\"}" ;;
  "secret list") echo "${HAS:-[]}" ;;
  "api -X") echo '{"pem":"THE-KEY","client_id":"Iv1.abc","html_url":"https://github.com/apps/stonekey-acme"}' ;;
  "secret set") [ -z "${REFUSE:-}" ] || { echo "HTTP 403" >&2; exit 1; }; cat >"$T/key" ;;
esac
G
  chmod +x "$T/bin/gh"
}
teardown() { [ -z "${pid:-}" ] || kill "$pid" 2>/dev/null || true; }

start() { # leaves the page in $page and its address in $at
  python3 "$BATS_TEST_DIRNAME/../scripts/github-app.py" >"$T/out" 2>&1 3>&- & pid=$!
  for _ in $(seq 50); do at="$(grep -o 'http://127[^ ]*' "$T/out" || true)"; [ -z "$at" ] || break; sleep 0.1; done
  page="$(curl -s "$at/")"; state="$(sed -n 's/.*state=\([^'"'"']*\).*/\1/p' <<<"$page")"
}
status() { curl -s -o /dev/null -w '%{http_code}' "$@"; }

@test "github app: asks for what it needs, and keeps the key without showing it" {
  start
  [[ "$page" == *"action='https://github.com/settings/apps/new?state="* ]] || false
  asked="$(sed -n "s/.*name=manifest value='\([^']*\)'.*/\1/p" <<<"$page" | sed 's/&quot;/"/g')"
  [ "$(yq -p json -oj -I0 '.default_permissions' <<<"$asked")" = '{"contents":"read","checks":"write","issues":"write"}' ]
  [ "$(yq -p json '.public' <<<"$asked")" = false ]
  [ "$(status "$at/done?code=abc&state=$state")" = 200 ]; wait "$pid"
  [ "$(cat "$T/key")" = THE-KEY ]
  grep -q '^api -X POST app-manifests/abc/conversions$' "$T/calls"
  grep -q '^variable set STONEKEY_APP_CLIENT_ID --repo acme/platform --body Iv1.abc$' "$T/calls"
  ! grep -q THE-KEY "$T/out" "$T/calls" || false
}

@test "github app: only an answer to our own question counts" {
  start
  [ "$(status "$at/done?code=abc&state=wrong")" = 404 ]
  [ "$(status "$at/done?code=abc")" = 404 ]
  [ "$(status "$at/done?code=../user&state=$state")" = 404 ]
  [ "$(status -H 'Host: elsewhere.example' "$at/")" = 403 ]
  ! grep -q '^api' "$T/calls" || false
}

@test "github app: an organisation's is made in the organisation" {
  ORG=true start
  [[ "$page" == *"action='https://github.com/organizations/acme/settings/apps/new?state="* ]] || false
}

@test "github app: a repository that has one keeps it" {
  HAS='[{"name":"STONEKEY_APP_KEY"}]' run python3 "$BATS_TEST_DIRNAME/../scripts/github-app.py"
  [ "$status" -eq 1 ]; [[ "$output" == *"already has an App"* ]] || false
}

@test "github app: says so when the key can't be kept" {
  REFUSE=1 start
  [ "$(status "$at/done?code=abc&state=$state")" = 500 ]; ! wait "$pid" || false
  grep -q "doesn't have its key" "$T/out"; ! grep -q THE-KEY "$T/out" || false
}
