#!/usr/bin/env bash
# Services in repositories of their own (docs/platform/github-delivery.md). Separate steps, so each gets only the rights it
# needs (.github/workflows/tenants.yml):
#
#   tenants.sh find                    commits without an answer from us, as a JSON list: the newest of every branch, in every
#                                      repository the GitHub App is installed on. Private ones only if ours is private
#   tenants.sh check <repo-dir> <out> [patch]  check every service in it. <out> gets "success" or "failure", and then what it said.
#                                      With <patch>, an absolute path: also save what to deliver there (deliver.sh copy)
#   tenants.sh answer <out>            put that on the commit
#
# Env: APP, the App's slug (find); REPOSITORY and REPOSITORY_ID (check, and SOURCE_SHA with a patch); REPOSITORY, SHA, MAIN and RUN_URL (answer).
# find and answer talk to GitHub through gh, with GH_TOKEN. find reads PLATFORM_PRIVATE (true or false), and AGAIN=true
# to list every default branch, also if we answered: after a lock, or a change to the platform.
set -euo pipefail
infra="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=shared.sh
. "$infra/platform/render/shared.sh"
# Another name for a deploy: a commit that was checked on a branch, and then became the default branch, still has to be delivered.
check_name() { if [ "$1" = true ]; then echo "stonekey deploy"; else echo stonekey; fi; } # <default branch?>

find_new() {
  local repository id main archived private sha branch on_main name repositories branches answers seen row mains=() rows=()
  # Into variables first, so no answer from GitHub is an error and not an empty list.
  repositories="$(gh api --paginate installation/repositories --jq '.repositories[] | [.full_name, .id, .default_branch, .archived, .private] | @tsv')"
  while IFS=$'\t' read -r repository id main archived private; do
    [ "$archived" = false ] || continue
    # Ours is the platform and not a tenant, also when the App is installed on it. Its example service is for tests.
    [ "$repository" != "$PLATFORM_REPO" ] || continue
    # Our logs and artifacts are public when we are: a private repository's name and files must not get there.
    [ "$private" = false ] || [ "${PLATFORM_PRIVATE:-}" = true ] || continue
    branches="$(gh api --paginate "repos/$repository/branches?per_page=100" --jq '.[] | [.commit.sha, .name] | @tsv')"
    seen=" "
    # The default branch first: a commit on two branches counts as that one.
    while IFS=$'\t' read -r sha branch; do
      [ -n "$sha" ] || continue
      case "$seen" in *" $sha "*) continue ;; esac; seen="$seen$sha "
      # Only our own answer counts: a tenant can make a check with any name.
      on_main=false; [ "$branch" != "$main" ] || on_main=true
      name="$(check_name $on_main)"
      answers="$(gh api "repos/$repository/commits/$sha/check-runs?check_name=${name/ /%20}" --jq '.check_runs[] | [.name, .app.slug] | @tsv')"
      [ "$on_main ${AGAIN:-}" = "true true" ] || ! grep -qxF "$name"$'\t'"$APP" <<<"$answers" || continue
      row="{\"repository\":\"$repository\",\"id\":\"$id\",\"sha\":\"$sha\",\"main\":$on_main}"
      if [ "$on_main" = true ]; then mains+=("$row"); else rows+=("$row"); fi
    done < <(M="$main" awk -F'\t' '$2 == ENVIRON["M"] { print; next } { rest = rest $0 "\n" } END { printf "%s", rest }' <<<"$branches")
  done <<<"$repositories"
  # Deliveries first, so one repository with many branches can't hold up another's.
  rows=(${mains[@]+"${mains[@]}"} ${rows[@]+"${rows[@]}"})
  # shortcut: 50 a run, the rest waits for the next one. More before there are 50 repositories: with AGAIN the same 50 come first every time.
  local list=(${rows[@]+"${rows[@]:0:50}"}) IFS=,; echo "[${list[*]-}]"
}

still_running() { # <the services in the repository, with spaces around each>: the others in the deploy repository
  local d; for d in "${DEPLOY_DIR:-$infra/build/deploy}"/clusters/*/*/*/*/"$(tr '[:upper:]' '[:lower:]' <<<"$REPOSITORY")"/*/; do
    d="$(basename "$d")"; case "$1" in *" $d "*) ;; *) [ "$d" = '*' ] || echo "$d" ;; esac
  done | sort -u | paste -sd, - | sed 's/,/, /g'
}

check() { # <repo-dir> <out> [patch]
  local repo result=success found="" broken="" services=" " log; repo="$(cd "$1" && pwd)"; log="$(mktemp)"
  # A link could point at a file of ours, and its content end up in the answer.
  if [ -n "$(find "$repo" -name .git -prune -o -type l \( -name CODEOWNERS -o -name .github -o -name docs -o -name catalog-info.yaml -o -name deploy \) -print)" ]; then
    echo "error: CODEOWNERS, .github, docs, catalog-info.yaml and deploy can't be symlinks" >"$log"; result=failure
  else
    while IFS= read -r f; do
      found=1
      # Each render builds on the one before, so the last patch has every service.
      if [ -z "${3:-}" ]; then REPO_DIR="$repo" "$infra/platform/render/validate.sh" "$(dirname "$f")" >>"$log" 2>&1 || result=failure
      else
        REPO_DIR="$repo" "$infra/platform/render/deliver.sh" render "$(dirname "$f")" "$3" >>"$log" 2>&1 || result=failure broken=1
        services="$services$(yq 'select(.kind == "Component") | .metadata.name' "$f") "
        [ ! -s "$3.held" ] || result=failure # by a LOCK. The rest is delivered
      fi
    done < <(find "$repo" -name .git -prune -o -type f -name catalog-info.yaml -print | sort)
    [ -n "$found" ] || { echo "error: no catalog-info.yaml in this repository" >"$log"; result=failure; }
  fi
  # All of its services or none.
  [ -z "$broken" ] || rm -f "$3"
  # Production isn't in the patch. And no longer being in the repository removes nothing (docs/platform/tenant-delivery.md).
  local not="" gone=""
  if [ -n "${3:-}" ]; then
    not="^[^ ]*, production:"
    [ -n "$broken" ] || gone="$(still_running "$services")"
  fi
  # What it rendered where is noise here. GitHub takes 65535 characters.
  { echo "$result"
    [ -z "$gone" ] || echo "still running, but no longer in this repository: $gone. Ask the platform to remove it"
    sed -nE 's#^rendered [^/]*/([^/]*)/.*/([^/ ]*) \(.*\) with (chart .*)#\2, \1: \3#p' "$log" | sort -u | { grep -vE "${not:-^$}" || true; }
    [ -z "$not" ] || ! grep -E '^rendered [^/]*/production/' "$log" >/dev/null || echo "production: checked, but not delivered from GitHub yet"
    sed -E "s/$(printf '\033')\[[0-9;]*m//g; s#$repo/##g" "$log" | { grep -vE '^(note:|rendered |valid: |Summary:|$)| INF ' || true; } | awk '!seen[$0]++' | tail -60 | cut -c1-500; } >"$2"; rm "$log"
}

answer() { # <out>
  local result title name; name="$(check_name "$MAIN")"; result="$(head -1 "$1")"
  case "$result" in success) title="Ready to deploy" ;; failure) title="Stopped: this would not be deployed" ;; *) echo "error: no result in $1" >&2; exit 1 ;; esac
  if [ "$MAIN $result" = "true success" ]; then
    title="Delivered: running within a few minutes"
    ! grep -q '^still running' "$1" || title="Delivered, but something that is not asked for any more still runs"
  fi
  # Indented, so nothing a tenant wrote is read as markup.
  gh api "repos/$REPOSITORY/check-runs" -f name="$name" -f head_sha="$SHA" -f status=completed -f conclusion="$result" -f details_url="$RUN_URL" \
    -f "output[title]=$title" -f "output[summary]=$(tail -n +2 "$1" | sed 's/^/    /')

Run the same check yourself, with a checkout of Stonekey: \`platform/render/validate.sh <service-folder>\`" --jq .html_url
}

case "${1:-}" in
  find) find_new ;;
  check) check "$2" "$3" "${4:-}" ;;
  answer) answer "$2" ;;
  *) sed -n '2,13s/^# \{0,1\}//p' "$0" >&2; exit 2 ;;
esac
