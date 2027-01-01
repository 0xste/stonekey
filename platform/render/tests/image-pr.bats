#!/usr/bin/env bats
# The script in .github/workflows/image-pr.yml. gh is a stand-in here.

setup() {
  T="$BATS_TEST_TMPDIR"; mkdir -p "$T/bin" "$T/run"; export T PATH="$T/bin:$PATH"
  yq '.jobs.open.steps[0].run' "$BATS_TEST_DIRNAME/../../../.github/workflows/image-pr.yml" >"$T/script"
  export GITHUB_REPOSITORY=acme/shop GITHUB_SERVER_URL=https://example.com GITHUB_RUN_ID=5 GITHUB_STEP_SUMMARY=/dev/null MAIN=main SERVICE=api
  GITHUB_SHA="$(printf 'b%.0s' $(seq 40))"; DIGEST="sha256:$(printf '2%.0s' $(seq 64))"; export GITHUB_SHA DIGEST
  old="$(printf 'a%.0s' $(seq 40))"; echo 1 >"$T/changed"; echo behind >"$T/status"
  printf 'image:\n  name: api\n  tag: %s # ours\n\n  digest: sha256:%s\nprobes: { port: http }\n' "$old" "$(printf '1%.0s' $(seq 64))" >"$T/main"
  echo '[{"number":8,"isCrossRepository":true}]' >"$T/prs"   # a stranger's, from a branch with our name
  cat >"$T/bin/gh" <<'GH'
#!/usr/bin/env bash
case "$*" in
  *commits/$GITHUB_SHA*) cat "$T/changed" ;;
  *contents/*ref=main*) cat "$T/main" ;;
  *contents/*) cat "$T/branch" ;;
  *matching-refs*) [ ! -e "$T/branch" ] || echo 0ld ;;
  *compare/*) cat "$T/status" ;;
  *git/ref/heads/main*) echo ba5e ;;
  *git/trees*) cp values.yaml "$T/new"; echo 7ree ;;
  *git/commits*) echo c0mm17 ;;
  "pr list"*) yq -p json -oy -r "${*: -1}" "$T/prs" ;; # the same filter means the same to yq
  *) echo "$*" >>"$T/sent" ;;
esac
GH
  chmod +x "$T/bin/gh"
}
open() { rm -f "$T/sent" "$T/new"; run bash -eo pipefail -c 'cd "$T/run" && rm -f * && . "$T/script"'; echo "$output"; }

@test "image: a new one gets a pull request that changes only its two lines" {
  open; [ "$status" -eq 0 ]
  [ "$(diff "$T/main" "$T/new" | grep '^>')" = "$(printf '>   tag: %s # ours\n>   digest: %s' "$GITHUB_SHA" "$DIGEST")" ]
  grep -q '^api repos/acme/shop/git/refs -f ref=refs/heads/stonekey/image-api -f sha=c0mm17$' "$T/sent"
  grep -q '^pr create .*--head stonekey/image-api --title chore(api): deploy bbbbbbb' "$T/sent"
}

@test "image: a later one updates the same pull request" {
  cp "$T/main" "$T/branch"; echo '[{"number":8,"isCrossRepository":true},{"number":9,"isCrossRepository":false}]' >"$T/prs"; open; [ "$status" -eq 0 ]
  grep -q '^api -X PATCH .*/git/refs/heads/stonekey/image-api -f sha=c0mm17 -F force=true' "$T/sent"; grep -q '^pr edit 9 ' "$T/sent"; ! grep -q 'pr create' "$T/sent" || false
}

@test "image: an older build never replaces a newer one, and a change to settings only opens nothing" {
  echo ahead >"$T/status"; open; [ "$status" -eq 0 ]; [ ! -e "$T/sent" ]; grep -q 'newer' <<<"$output"
  sed -i.bak "s/$old/$GITHUB_SHA/" "$T/main"; echo identical >"$T/status"; open; [ "$status" -eq 0 ]; [ ! -e "$T/sent" ]; grep -q 'already on main' <<<"$output"
  echo behind >"$T/status"; echo 0 >"$T/changed"; open; [ "$status" -eq 0 ]; [ ! -e "$T/sent" ]
}

@test "image: a wrong service or digest, or values without an image, is refused" {
  SERVICE=../x open; [ "$status" -ne 0 ]; [ ! -e "$T/sent" ]
  DIGEST=latest open; [ "$status" -ne 0 ]; [ ! -e "$T/sent" ]
  echo 'image: { name: api }' >"$T/main"; open; [ "$status" -ne 0 ]; [ ! -e "$T/sent" ]; grep -q 'needs image.tag' <<<"$output"
}

@test "image: only a build of the repository's own default branch may open one, never a pull request" {
  [ "$(yq '.jobs.open.if' "$BATS_TEST_DIRNAME/../../../.github/workflows/image-pr.yml")" = \
    "contains(fromJSON('[\"push\", \"workflow_dispatch\", \"schedule\"]'), github.event_name) && github.ref == format('refs/heads/{0}', github.event.repository.default_branch)" ]
}
