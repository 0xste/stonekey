#!/usr/bin/env bash
# Services in repositories of their own (docs/platform/github-delivery.md). Separate steps, so each gets only the rights it
# needs (.github/workflows/tenants.yml):
#
#   tenants.sh find                    commits without an answer from us, as a JSON list: the newest of every branch, in every
#                                      repository the GitHub App is installed on. Private ones only if ours is private
#   tenants.sh check <repo-dir> <out>  check every service in it. <out> gets "success" or "failure", and then what it said
#   tenants.sh answer <out>            put that on the commit
#
# Env: APP, the App's slug (find); REPOSITORY and REPOSITORY_ID (check); REPOSITORY, SHA and RUN_URL (answer).
# find and answer talk to GitHub through gh, with GH_TOKEN. find reads PLATFORM_PRIVATE (true or false).
set -euo pipefail
infra="$(cd "$(dirname "$0")/../.." && pwd)"
CHECK=stonekey

find_new() {
  local repository id main archived private sha branch repositories branches answers seen rows=()
  # Into variables first, so no answer from GitHub is an error and not an empty list.
  repositories="$(gh api --paginate installation/repositories --jq '.repositories[] | [.full_name, .id, .default_branch, .archived, .private] | @tsv')"
  while IFS=$'\t' read -r repository id main archived private; do
    [ "$archived" = false ] || continue
    # Our logs and artifacts are public when we are: a private repository's name and files must not get there.
    [ "$private" = false ] || [ "${PLATFORM_PRIVATE:-}" = true ] || continue
    branches="$(gh api --paginate "repos/$repository/branches?per_page=100" --jq '.[] | [.commit.sha, .name] | @tsv')"
    seen=" "
    # The default branch first: a commit on two branches counts as that one.
    while IFS=$'\t' read -r sha branch; do
      [ -n "$sha" ] || continue
      case "$seen" in *" $sha "*) continue ;; esac; seen="$seen$sha "
      # Only our own answer counts: a tenant can make a check with any name.
      answers="$(gh api "repos/$repository/commits/$sha/check-runs?check_name=$CHECK" --jq '.check_runs[].app.slug')"
      ! grep -qxF "$APP" <<<"$answers" || continue
      rows+=("{\"repository\":\"$repository\",\"id\":\"$id\",\"sha\":\"$sha\",\"main\":$([ "$branch" = "$main" ] && echo true || echo false)}")
    done < <(M="$main" awk -F'\t' '$2 == ENVIRON["M"] { print; next } { rest = rest $0 "\n" } END { printf "%s", rest }' <<<"$branches")
  done <<<"$repositories"
  # shortcut: 50 a run, the rest waits for the next one. More when tenants have to wait for it.
  local list=(${rows[@]+"${rows[@]:0:50}"}) IFS=,; echo "[${list[*]-}]"
}

check() { # <repo-dir> <out>
  local repo result=success found="" log; repo="$(cd "$1" && pwd)"; log="$(mktemp)"
  # A link could point at a file of ours, and its content end up in the answer.
  if [ -n "$(find "$repo" -name .git -prune -o -type l \( -name CODEOWNERS -o -name .github -o -name docs -o -name catalog-info.yaml -o -name deploy \) -print)" ]; then
    echo "error: CODEOWNERS, .github, docs, catalog-info.yaml and deploy can't be symlinks" >"$log"; result=failure
  else
    while IFS= read -r f; do
      found=1
      REPO_DIR="$repo" "$infra/platform/render/validate.sh" "$(dirname "$f")" >>"$log" 2>&1 || result=failure
    done < <(find "$repo" -name .git -prune -o -type f -name catalog-info.yaml -print | sort)
    [ -n "$found" ] || { echo "error: no catalog-info.yaml in this repository" >"$log"; result=failure; }
  fi
  # What it rendered where is noise here. GitHub takes 65535 characters.
  { echo "$result"; sed -E "s/$(printf '\033')\[[0-9;]*m//g; s#$repo/##g" "$log" | grep -vE '^(note:|rendered |Summary:|$)| INF ' | tail -60 | cut -c1-500; } >"$2"; rm "$log"
}

answer() { # <out>
  local result title; result="$(head -1 "$1")"
  case "$result" in success) title="Ready to deploy" ;; failure) title="Stopped: this would not be deployed" ;; *) echo "error: no result in $1" >&2; exit 1 ;; esac
  # Indented, so nothing a tenant wrote is read as markup.
  gh api "repos/$REPOSITORY/check-runs" -f name="$CHECK" -f head_sha="$SHA" -f status=completed -f conclusion="$result" -f details_url="$RUN_URL" \
    -f "output[title]=$title" -f "output[summary]=$(tail -n +2 "$1" | sed 's/^/    /')

Run the same check yourself, with a checkout of Stonekey: \`platform/render/validate.sh <service-folder>\`" --jq .html_url
}

case "${1:-}" in
  find) find_new ;;
  check) check "$2" "$3" ;;
  answer) answer "$2" ;;
  *) sed -n '2,12s/^# \{0,1\}//p' "$0" >&2; exit 2 ;;
esac
