#!/usr/bin/env bash
# Make the repository that says what runs on the clusters (docs/platform/github-delivery.md): <this repository>-deploy.
# Only the bot can push to it, with a key that this puts straight into the Actions secrets and shows nobody.
# Run it again to replace the key, or to put the settings back.
#
# Requires: gh, signed in as someone who owns both, and ssh-keygen
set -euo pipefail
PLATFORM_REPO="$(gh repo view --json nameWithOwner --jq .nameWithOwner)" # of the folder this runs in
DEPLOY_REPO="$PLATFORM_REPO-deploy" # as in platform/render/shared.sh
KEY="stonekey bot"
send() { gh api -X "$1" "$2" --input - >/dev/null; } # <method> <path>, with JSON on stdin

if ! gh repo view "$DEPLOY_REPO" --json name >/dev/null 2>&1; then
  visibility="$(gh repo view "$PLATFORM_REPO" --json visibility --jq '.visibility | ascii_downcase')"
  # Argo CD can't read SHA-256 repositories.
  gh repo create "$DEPLOY_REPO" "--$visibility" --hash-algorithm sha1 --add-readme --description "What runs on the clusters. Written by the bot of $PLATFORM_REPO, never by hand" >/dev/null
fi
echo '{"has_issues":false,"has_projects":false,"has_wiki":false,"allow_merge_commit":false,"allow_rebase_merge":false,"allow_squash_merge":true,"delete_branch_on_merge":true,"pull_request_creation_policy":"collaborators_only"}' | send PATCH "repos/$DEPLOY_REPO"
echo '{"enabled":false}' | send PUT "repos/$DEPLOY_REPO/actions/permissions" # nothing runs there

rules="$(gh api "repos/$DEPLOY_REPO/rulesets" --jq '.[] | [.id, .name] | @tsv')"
ruleset() { # <name> <rules> <who may pass> [branch or tag, and which: the default branch]
  local id; id="$(N="$1" awk -F'\t' '$2 == ENVIRON["N"] { print $1; exit }' <<<"$rules")"
  echo "{\"name\":\"$1\",\"target\":\"${4:-branch}\",\"enforcement\":\"active\",\"conditions\":{\"ref_name\":{\"include\":[\"${5:-~DEFAULT_BRANCH}\"],\"exclude\":[]}},\"rules\":[$2],\"bypass_actors\":[$3]}" |
    if [ -n "$id" ]; then send PUT "repos/$DEPLOY_REPO/rulesets/$id"; else send POST "repos/$DEPLOY_REPO/rulesets"; fi
}
ruleset "history stays" '{"type":"deletion"},{"type":"non_fast_forward"},{"type":"required_linear_history"}' ""
# The key may push. An admin (role 5) only through a pull request, for a LOCK or in an emergency.
ruleset "only the bot pushes" '{"type":"update"}' '{"actor_id":null,"actor_type":"DeployKey","bypass_mode":"always"},{"actor_id":5,"actor_type":"RepositoryRole","bypass_mode":"pull_request"}'
# So the key can push to main and nowhere else.
admin='{"actor_id":5,"actor_type":"RepositoryRole","bypass_mode":"always"}'
ruleset "no other branches" '{"type":"creation"}' "$admin" branch "~ALL"
ruleset "no tags" '{"type":"creation"}' "$admin" tag "~ALL"

# The key is for workflows on main only, so not for one that a pull request changed.
echo '{"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}' | send PUT "repos/$PLATFORM_REPO/environments/deploy"
branches="$(gh api "repos/$PLATFORM_REPO/environments/deploy/deployment-branch-policies" --jq '.branch_policies[].name')"
grep -qx main <<<"$branches" || echo '{"name":"main"}' | send POST "repos/$PLATFORM_REPO/environments/deploy/deployment-branch-policies"

old="$(gh api "repos/$DEPLOY_REPO/keys" --jq '.[] | [.id, .title] | @tsv' | K="$KEY" awk -F'\t' '$2 == ENVIRON["K"] { print $1 }')"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
ssh-keygen -q -t ed25519 -N '' -C "$KEY" -f "$tmp/key"
gh repo deploy-key add "$tmp/key.pub" --repo "$DEPLOY_REPO" --title "$KEY" --allow-write >/dev/null
gh secret set STONEKEY_DEPLOY_KEY --repo "$PLATFORM_REPO" --env deploy <"$tmp/key" >/dev/null
for id in $old; do gh api -X DELETE "repos/$DEPLOY_REPO/keys/$id" >/dev/null; done
echo "ready: https://github.com/$DEPLOY_REPO"
