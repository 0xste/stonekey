#!/usr/bin/env bats
# Each test protects a decision, not an output: docs/architecture.md says which, and what to do when one fails.
# They find their own inputs, compare fresh output, and fail when there is nothing to check.

setup_file() { # the example service, on every real cluster, once for all tests
  export INFRA; INFRA="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
  export A="$BATS_FILE_TMPDIR" EX="$INFRA/tenant/example-service/.stonekey/example-api" REPOSITORY=example-org/example-service
  export REAL="$A/real/deploy"
  yq '.clusters |= map(select(.provider != "kind"))' "$INFRA/platform/inventory/clusters.yaml" >"$A/clusters.yaml"
  render "$A/clusters.yaml" "$INFRA/platform/inventory/regions.yaml" "$REAL" "$EX"
}
render() { INVENTORY="$1" REGIONS="$2" GITOPS_DIR="$3" GITOPS_MODE=monorepo "$INFRA/platform/render/stonekey-render.sh" "$4" >/dev/null; }
rule() { printf 'RULE  %s\nWHY   %s\nDO    %s\n' "$@"; } # bats shows this only when the test fails
some() { [ -n "$1" ] || { echo "found nothing to check: this test has gone blind"; return 1; }; }
none() { [ -z "$1" ] || { printf 'FOUND\n%s\n' "$1"; return 1; }; }

@test "architecture: a new provider needs only data" {
  rule "Nothing in the scripts depends on a provider's name" "The next cloud is a row in the inventory, not a code change" \
    "Put the difference in the inventory or in platform/targets/"
  yq '(.clusters[] | select(.provider != "kind") | .provider) |= "madeup-" + .' "$A/clusters.yaml" >"$A/new-clusters.yaml"
  yq '(.regions[].providers, .environments[].domain) |= with_entries(.key |= "madeup-" + .)' \
    "$INFRA/platform/inventory/regions.yaml" >"$A/new-regions.yaml"
  render "$A/new-clusters.yaml" "$A/new-regions.yaml" "$A/new/deploy" "$EX"
  providers="$(yq '.clusters[].provider | select(. != "kind")' "$A/clusters.yaml" | sort -u)"; some "$providers"
  find "$A/new" -type f -exec sed -i.bak 's/madeup-//g' {} + ; find "$A/new" -name '*.bak' -delete
  # Two differences are on purpose: a bucket's ID is made from the provider's name, and only EKS links a role to a pod by an object.
  for t in real new; do
    cp -R "$A/$t/deploy/clusters" "$A/$t-names"
    find "$A/$t-names" -type d -name _buckets -prune -exec rm -rf {} +
    find "$A/$t-names" -path '*/_hub/*' -name '*.yaml' -exec yq -i 'select(.kind != "PodIdentityAssociation")' {} \;
  done
  for p in $providers; do diff -r "$A/real-names/$p" "$A/new-names/madeup-$p"; done
  diff -r "$A/real-names/_hub" "$A/new-names/_hub"
}

@test "architecture: a tenant's files and the claims name no cloud" {
  rule "Tenants say what they need, not where it runs" "The same files work on every provider, so a service can move" \
    "Work it out in the renderer or a composition, from the cluster's row in the inventory"
  words="$({ yq '.clusters[] | select(.provider != "kind") | (.provider, .target, .storage) | select(.)' "$A/clusters.yaml"
    yq '.regions[].providers[]' "$INFRA/platform/inventory/regions.yaml"; } | sort -u | paste -sd'|' -)"; some "$words"
  tenant="$(find "$EX" -name '*.yaml' -exec yq -N '.. | (key, select(tag == "!!str"))' {} +)"; some "$tenant"
  claims="$(yq -N '.spec.versions[].schema | .. | select(has("properties")) | .properties | to_entries[] | (.key, .value.enum[], .value.default)' \
    "$INFRA"/claims/*/definition.yaml)"; some "$claims"
  none "$(printf '%s\n%s\n' "$tenant" "$claims" | grep -wiE "$words|aws|google|azure" | sort -u)"
}

@test "architecture: a tenant can't override what the platform sets" {
  rule "Everything under global, and the service's names, come from the platform" \
    "Otherwise a service could claim another's address, identity or image registry" "Set the value in identity (cli/internal/render/chart.go)"
  mkdir -p "$A/attack/.stonekey"; cp -R "$EX" "$A/attack/.stonekey/"; cp "$EX/../../CODEOWNERS" "$A/attack/"
  yq '{"global": .global, "fullnameOverride": "", "serviceAccount": {"name": ""}, "dns": {"target": ""}}
    | (.. | select(tag == "!!str")) = "attacked" | (.. | select(tag == "!!seq")) = ["attacked"] | (.. | select(tag == "!!bool")) |= not' \
    "$INFRA/charts/workload/values.yaml" >"$A/attack.yaml"
  some "$(grep attacked "$A/attack.yaml")"
  for e in $(yq '.environments | keys | .[]' "$INFRA/platform/inventory/regions.yaml"); do
    f="$A/attack/.stonekey/example-api/$e/values.yaml"; mkdir -p "${f%/*}"; [ -f "$f" ] || echo '{}' >"$f"
    yq -i '. *= load(strenv(A) + "/attack.yaml")' "$f"
  done
  render "$A/clusters.yaml" "$INFRA/platform/inventory/regions.yaml" "$A/attacked/deploy" "$A/attack/.stonekey/example-api"
  some "$(find "$REAL" -name workload.yaml)"
  diff -r -x RENDER_INFO "$REAL" "$A/attacked/deploy" # that file names the values files used
}

@test "architecture: nothing local reaches a real cluster" {
  rule "What is made for a laptop stays there" "Test keys and sign-ins are public" "Make it depend on the inventory, or keep it in local/"
  # Known and not fixed yet, needed before the first real hub. Delete the line with the fix.
  known='http://localhost:8200/ui/vault/auth/oidc/oidc/callback'
  names="$( (cd "$INFRA/local/emulators" && ls -d */ | sed 's|/$|[.]|'; cd ../storage && ls *.conf | sed 's|[.]conf$|[.]|')
    yq '.clusters[] | select(.provider == "kind") | .cluster' "$INFRA/platform/inventory/clusters.yaml")"; some "$names"
  sed_known=(); while read -r k; do
    grep -rqF "$k" "$REAL" || { echo "no longer there, so take it off the list: $k"; return 1; }
    sed_known+=(-e "s|$k||g")
  done <<<"$known"
  found="$(find "$REAL" -type f -exec sed "${sed_known[@]}" {} + | grep -E "$(paste -sd'|' - <<<"$names")|git-server|localhost|local-only" || true)"
  none "$found"
}

@test "architecture: everything Argo CD installs is pinned, and comes from git" {
  rule "Every version is exact, and every source is our own repository or a pinned chart" \
    "The same commit must give the same platform, on every hub and after a disaster" "Write the full version, or add the digest"
  TETRAGON=on NO_COMMIT=1 GITOPS_DIR="$A/published" "$INFRA/platform/render/publish-platform.sh" >/dev/null
  all="$(find "$A/published" -name '*.yaml')"; some "$all"
  repo="$(yq -N 'select(.kind == "Secret") | .stringData.url // ""' "$A/published/platform/hub/root-apps.yaml" | grep . | sort -u)"; some "$repo"

  sources="$(yq -N '.. | select(has("repoURL")) | (.chart // "git") + " " + .repoURL + " " + (.targetRevision // .revision // "none")' $all | sort -u)"
  some "$sources"
  none "$(grep -vE '^[^ ]+ [^ ]+ v?[0-9]+\.[0-9]+\.[0-9]+$' <<<"$sources" | grep -vxE "git $repo (main|none)" || true)"

  images="$(yq -N '(.. | select(tag == "!!map" and has("image")) | .image | (select(tag == "!!str"), (select(has("tag")) | .repository + ":" + .tag))),
    (select(.kind == "Provider" or .kind == "Function") | .spec.package)' $all | sort -u)"; some "$images"
  # The one of KIND's storage comes with the node and is never pulled (postgres.bats).
  none "$(grep -vE '@sha256:[0-9a-f]{64}$|:v?[0-9]+\.[0-9]+\.[0-9]+([-+.][0-9A-Za-z.-]+)?$|^docker.io/kindest/local-path-provisioner:v[0-9]{8}-[0-9a-f]{8}$' <<<"$images" || true)"

  # Argo CD must never remove itself.
  [ "$(yq -N 'select(.kind == "Application" and .metadata.name == "argocd") | .spec.syncPolicy.automated.prune' $all | sort -u)" = false ]
}

@test "architecture: every policy refuses when Kyverno is down, and is tested" {
  rule "No answer means no new pod, for tenants only" "Otherwise taking Kyverno down is the way in, or stops the platform repairing itself" \
    "failurePolicy: Fail, a namespaceSelector on stonekey.xyz/tenant, and a case that must fail in platform/policy-tests/"
  all="$(yq -N 'select(.kind == "*ValidatingPolicy") | .metadata.name' "$INFRA"/platform/workload/policies/*.yaml)"; some "$all"
  for p in $all; do
    echo "policy: $p"
    [ "$(P="$p" yq -N 'select(.metadata.name == strenv(P)) | .spec.failurePolicy' "$INFRA"/platform/workload/policies/*.yaml)" = Fail ]
    P="$p" yq -N 'select(.metadata.name == strenv(P)) | .spec.matchConstraints.namespaceSelector' "$INFRA"/platform/workload/policies/*.yaml | grep -q stonekey.xyz/tenant
    P="$p" yq -e '.results[] | select(.policy == strenv(P) and .result == "fail")' "$INFRA/platform/policy-tests/kyverno-test.yaml" >/dev/null
  done
}

@test "architecture: a hub can run in any cloud" {
  rule "What a hub installs depends on the clusters it serves, never on where it runs itself" "If its cloud is lost, we build the same hub in another one" \
    "Read it from the clusters that name this hub, not from the hub's own row"
  for hub in $(yq '.clusters[] | select(.role == "mgmt") | .cluster' "$A/clusters.yaml"); do
    for in in here elsewhere; do
      IN="$in" yq '(.clusters[] | select(.role == "mgmt")).provider = strenv(IN)' "$A/clusters.yaml" >"$A/$in.yaml"
      HUB="$hub" INVENTORY="$A/$in.yaml" NO_COMMIT=1 GITOPS_DIR="$A/hub-$in/$hub" "$INFRA/platform/render/publish-platform.sh" >/dev/null
      INVENTORY="$A/$in.yaml" GITOPS_DIR="$A/hub-$in/tenants" GITOPS_MODE=monorepo "$INFRA/platform/render/stonekey-render.sh" "$EX" >/dev/null
    done
  done
  some "$(find "$A/hub-here" -name root-apps.yaml)"
  diff -r "$A/hub-here" "$A/hub-elsewhere"
}

@test "architecture: this repository's name is set in one place" {
  rule "Only platform/inventory/platform.yaml has the name" "People copy this repository, and a name left behind trusts someone else's images" \
    'Read it from platform/inventory/platform.yaml'
  name="$(yq .repository "$INFRA/platform/inventory/platform.yaml")"; some "$name"
  [ "$(cd "$INFRA" && git grep -lF "$name" -- ':!*.md')" = platform/inventory/platform.yaml ]
}

@test "architecture: Argo CD has no project that allows everything" {
  rule "Applications name a project, and a project names its sources" \
    "Argo CD is admin everywhere, so one wrong application would be enough" "Add the chart's repository to the project platform, in platform/bootstrap/root-apps.yaml"
  TETRAGON=on NO_COMMIT=1 GITOPS_DIR="$A/published" "$INFRA/platform/render/publish-platform.sh" >/dev/null
  all="$(find "$A/published" -name '*.yaml')"; some "$all"
  project() { P="$1" yq -N "select(.kind == \"AppProject\" and .metadata.name == strenv(P)) | .spec | $2" $all; }
  project_step() { step ".kind == \"AppProject\" and .metadata.name == \"$1\""; }

  [ "$(project default '.description')" = "Closed on purpose" ]
  none "$(project default '(.sourceRepos[], .destinations[], .clusterResourceWhitelist[], .namespaceResourceWhitelist[])')"
  none "$(yq -N 'select(.kind == "AppProject") | select(.spec.sourceRepos[] | contains("*")) | .metadata.name' $all)"
  used="$(yq -N '(select(.kind == "Application") | .spec.project), (select(.kind == "ApplicationSet") | .spec.template.spec.project)' $all | sort -u)"; some "$used"
  none "$(grep -xE 'default|null|' <<<"$used" || true)"
  # Before the first application (each a step of its own), and default closes after the last.
  step() { yq -N "select($1) | .metadata.annotations.\"argocd.argoproj.io/sync-wave\" // \"0\"" $all | sort -n; }
  apps="$(step '.kind == "Application" or .kind == "ApplicationSet"')"; some "$apps"
  [ "$(project_step platform)" -lt "$(head -1 <<<"$apps")" ]
  [ "$(project_step default)" -gt "$(tail -1 <<<"$apps")" ]
  # Argo CD waits for cert-manager before it installs what needs a certificate from it.
  app_step() { step ".kind == \"Application\" and .metadata.name == \"$1\""; }
  [ "$(app_step cert-manager)" -lt "$(app_step cluster-api-operator)" ]
  # The platform's list is what it installs: no more, no less.
  [ "$(project platform '.sourceRepos[]' | sort -u)" = "$(yq -N 'select(.kind == "Application" or .kind == "ApplicationSet") | .. | select(has("repoURL")) | .repoURL' $all | sort -u)" ]
}

@test "architecture: Argo CD's page can't read Secrets, or change anything on the hub" {
  rule "The page gets only what it shows" "People sign in there, so it is the likeliest way in" "Leave the change to the controller"
  # One line each: <groups> <kinds> <verbs>
  rules="$(yq -N '.server.clusterRoleRules.rules[] | (.apiGroups | join(",")) + " " + (.resources | join(",")) + " " + (.verbs | join(","))' "$INFRA/local/values/argocd-values.yaml")"; some "$rules"
  none "$(grep -E '^[^ ]*\*|^ [^ ]*(secrets|configmaps|\*)' <<<"$rules" || true)"
  none "$(grep -v ' get$' <<<"$rules" | grep -vx ' events list,create' || true)"
  [ "$(yq '.server.clusterRoleRules.enabled' "$INFRA/local/values/argocd-values.yaml")" = true ]
}

@test "architecture: a Crossplane plugin reads only its own Secrets, and makes only its own kinds" {
  rule "Each plugin has its own identity, and its rights are in platform/hub/crossplane/rights" \
    "One broken plugin would have the keys to every cluster" "Give the plugin its kinds, and its Secret by name"
  x="$INFRA/platform/hub/crossplane"; all="$(find "$x/packages" "$x/rights" -name '*.yaml')"
  [ "$(yq '.rbacManager.deploy' "$INFRA/local/values/crossplane-values.yaml")" = false ]
  plugins="$(yq -N 'select(.kind == "Provider") | .metadata.name' $all | sort)"; some "$plugins"
  for p in $plugins; do
    export P="$p"
    [ "$(yq -N 'select(.kind == "Provider" and .metadata.name == strenv(P)) | .spec.runtimeConfigRef.name' $all)" = "$p" ]
    [ "$(yq -N 'select(.kind == "DeploymentRuntimeConfig" and .metadata.name == strenv(P)) | .spec.serviceAccountTemplate.metadata.name' $all)" = "$p" ]
    [ "$(yq -N 'select(.kind == "ClusterRole" and .metadata.name == strenv(P)) | .metadata.name' $all)" = "$p" ]
    # Without this it needs every Secret to read its own.
    [[ "$p" == *-family-* ]] || yq -N 'select(.kind == "DeploymentRuntimeConfig" and .metadata.name == strenv(P)) | .spec.deploymentTemplate.spec.template.spec.containers[0].args[]' $all | grep -qx -- --no-enable-secret-cache
  done
  # Everywhere on the hub: no Secrets at all. In crossplane-system: get, by name. In stonekey-postgres, those that pass on a database's key. One line each: <role> <groups> <kinds> <names> <verbs>
  rules() { yq -N "select(.kind == \"$1\")"' | .metadata.name as $n | .rules[] | [$n, (.apiGroups | join(",") | sub("^$", "core")), (.resources | join(",")), (.resourceNames // ["-"] | join(",")), (.verbs | join(","))] | join(" ")' $all; }
  some "$(rules ClusterRole)"; some "$(rules Role)"
  none "$(rules ClusterRole | awk '$2 ~ /[*]/ || "," $3 "," ~ /,secrets,/ || ($2 !~ /[.]/ && $3 ~ /[*]/)')"
  none "$(rules Role | awk '"," $3 "," ~ /,secrets,/ && ($4 == "-" || $5 != "get")' | grep -vxF -e "provider-vault core secrets - get,create,update,patch" -e "provider-kubernetes core secrets - get,update" -e "crossplane core secrets - get")"
  [ "$(yq -N 'select(.kind == "Role" and .rules[0].resources[0] == "secrets" and .rules[0].resourceNames == null) | .metadata.namespace + "/" + .metadata.name' $all | sort | xargs)" = "stonekey-postgres/crossplane stonekey-postgres/provider-kubernetes stonekey-postgres/provider-vault" ]
  # Who can make a role in the cloud: one plugin.
  [ "$(rules ClusterRole | awk '$1 != "crossplane-claims" && $2 ~ /iam[.]aws/ && $5 ~ /create|update|[*]/ { print $1 }' | sort -u)" = provider-aws-iam ]
}

@test "architecture: Crossplane can't delete a bucket" {
  rule "Nothing on the hub deletes a bucket" "A wrong merge or a broken plugin would take a tenant's files with it" \
    "Keep Delete out of managementPolicies, and delete out of the roles (docs/platform/data-deletion.md)"
  for f in "$INFRA"/claims/bucket/stored-bucket/composition-*.yaml; do
    policy="$(yq '.spec.pipeline[0].input.inline.template' "$f" | awk '/^---/ { bucket = 0 } /^kind: Bucket$/ { bucket = 1 } bucket && /managementPolicies:/')"; some "$policy"
    none "$(grep -E 'Delete|\*' <<<"$policy" || true)"
  done
  roles="$(yq -N 'select(.kind == "ClusterRole" or .kind == "Role") | .metadata.name as $n | .rules[] | select((.apiGroups | join(",")) | test("(^|,)([*]|s3[.]aws[.]m|storage[.]gcp[.]m)")) | select((.resources | join(",")) | test("(^|,)([*]|buckets)(,|$)")) | $n + " " + (.verbs | join(","))' "$INFRA"/platform/hub/crossplane/rights/*.yaml "$INFRA"/platform/hub/crossplane/core/*.yaml)"
  some "$roles"; none "$(grep -E ' .*(delete|\*)' <<<"$roles" || true)"
}

@test "architecture: Crossplane itself changes only its own namespace, and its rights fit its version" {
  rule "Crossplane's role is ours, and replaces the one in its chart" \
    "With the chart's role it may start programs anywhere, change every Secret and act as Argo CD" \
    "Give it the right in platform/hub/crossplane/core/rights.yaml, by name or in its own namespace"
  f="$INFRA/platform/hub/crossplane/core/rights.yaml"; app="$INFRA/platform/hub/addons/crossplane.yaml"
  # Argo CD applies the last of two with the same name, so ours comes after the chart.
  [ "$(yq '.spec.sources[-1].path' "$app")" = platform/crossplane ]
  [ "$(yq -N 'select(.kind == "ClusterRole" and .metadata.name == "crossplane") | .metadata.annotations["stonekey.xyz/compared-with"]' "$f")" = "$(yq '.spec.sources[0].targetRevision' "$app")" ]
  # On the whole hub it only looks at the kinds that aren't its own. One line each: <kinds> <verbs>
  wide="$(yq -N 'select(.kind == "ClusterRole") | .rules[] | select(.apiGroups[] | . == "" or . == "apps") | (.resources | join(",")) + " " + (.verbs | join(","))' "$f" | grep -v '^events ')"; some "$wide"
  none "$(grep -v ' list,watch$' <<<"$wide" || true)"
  none "$(yq -N 'select(.kind == "ClusterRole") | .rules[] | (.resources | join(",")) + " " + (.verbs | join(","))' "$f" | grep -E 'mutating|impersonate|escalate|roles|serviceaccounts.*\*' || true)"
}

@test "architecture: only the platform's own project deploys as admin" {
  rule "Every other Argo CD project has an identity of its own" "Without one, Argo CD deploys it with its own rights: admin on every cluster" \
    "Add destinationServiceAccounts to the project, and a Role for that identity"
  [ "$(yq '.configs.cm."application.sync.impersonation.enabled"' "$INFRA/local/values/argocd-values.yaml")" = true ]
  NO_COMMIT=1 GITOPS_DIR="$A/identity" "$INFRA/platform/render/publish-platform.sh" >/dev/null
  all="$(find "$A/identity" -name '*.yaml')"; some "$all"
  [ "$(yq -N 'select(.kind == "AppProject" and (.spec.destinations | length) > 0 and .spec.destinationServiceAccounts == null) | .metadata.name' $all | grep .)" = platform ]
  # The page may act as tenants' identities, and as nobody else: never everywhere, and never as the platform.
  none "$(yq -N 'select(.kind == "ClusterRole") | select(.rules[].verbs[] == "impersonate") | .metadata.name' $all "$INFRA/local/values/argocd-values.yaml" | grep . || true)"
  [ "$(yq -N 'select(.kind == "Role") | select(.rules[].verbs[] == "impersonate") | .metadata.namespace' $all | grep .)" = tenant-deployers ]
  none "$(yq -N 'select(.kind == "ServiceAccount" and .metadata.namespace == "tenant-deployers") | .metadata.name' $all | grep . || true)"
}

@test "architecture: every namespace on the hub refuses programs with root's rights" {
  rule "Each one has the restricted Pod Security level, but for those that can't" "The hub controls every cluster" \
    "Label it pod-security.kubernetes.io/enforce: restricted, and set the program's securityContext"
  # One line each: <name> <level>
  # shellcheck disable=SC2046 # one argument a file, and none of ours has a space
  written="$(cd "$INFRA" && yq -N 'select(.kind == "Namespace") | .metadata.name + " " + (.metadata.labels["pod-security.kubernetes.io/enforce"] // "none")' \
    $(grep -rlE '^kind: Namespace' platform/cluster-api platform/clusters platform/hub platform/telemetry claims local/emulators local/machines local/manifests --include='*.yaml' --exclude-dir=tests))"
  made="$(yq -N 'select(.kind == "Application" and (.spec.syncPolicy.syncOptions[] | . == "CreateNamespace=true")) | .spec.destination.namespace + " " + (.spec.syncPolicy.managedNamespaceMetadata.labels["pod-security.kubernetes.io/enforce"] // "none")' "$INFRA"/platform/hub/addons/*.yaml)"
  some "$written"; some "$made"
  # Reading the node's logs, and on a laptop its container runtime and a folder of it.
  none "$(printf '%s\n' "$written" "$made" | grep -v ' restricted$' | grep -vxE '(audit|capd-system|stonekey-system) privileged' || true)"
}

@test "architecture: no delivery job with a key builds our CLI, or runs one it didn't check" {
  rule "Only the job 'cli' builds it, without secrets" "What is downloaded and compiled next to the deploy key could use it"
  f="$INFRA/.github/workflows/tenants.yml"
  keys="$(yq '.jobs[] | select((.. | select(tag == "!!str")) | test("secrets\\.")) | key' "$f" | sort -u)"; some "$keys"
  [ "$(paste -sd' ' - <<<"$keys")" = "answer fetch find" ]
  [ "$(yq '.jobs[] | select(.steps[] | (.with.install_args // "") | test("(^| )go( |$)")) | key' "$f")" = cli ]
  for job in check answer; do
    # It is checked after everything else is downloaded, and every step that can render uses it.
    J=$job yq -e '.jobs[strenv(J)].steps | [.[] | (.uses // "") | test("download-artifact")] | to_entries | map(select(.value)) | .[-1].key' "$f" >"$BATS_TEST_TMPDIR/last"
    J=$job N="$(($(cat "$BATS_TEST_TMPDIR/last") + 1))" yq -e '.jobs[strenv(J)].steps[env(N)] | select(.env.SHA256 == "${{ needs.cli.outputs.sha256 }}" and (.run | test("sha256sum -c")))' "$f"
    [ "$(J=$job yq '.jobs[strenv(J)].steps[] | select((.run // "") | test("deliver copy|tenants check")) | .env.STONEKEY_CLI' "$f")" = '${{ runner.temp }}/cli/stonekey' ]
  done
}

@test "architecture: a change to what a tenant's render is made from delivers everything again, and waits its turn" {
  rule "tenants.yml starts on main for what a render reads, with AGAIN, and its runs queue" "Otherwise a merged change never reaches the tenants, and nobody notices"
  f="$INFRA/.github/workflows/tenants.yml"
  [ "$(yq '.on.push.branches | join(" ")' "$f")" = main ]
  [ "$(yq '.on.push.paths | join(" ")' "$f")" = "charts/** platform/targets/** platform/inventory/** platform/render/cli-version" ]
  for p in $(yq '.on.push.paths[] | sub("/\*\*$", "")' "$f"); do [ -e "$INFRA/$p" ]; done
  P="github.event_name == 'push'" yq -e '.jobs.find.steps[] | select(.id == "find") | .env.AGAIN | contains(strenv(P))' "$f"
  [ "$(yq '.concurrency | .queue + " " + (."cancel-in-progress" // false)' "$f")" = "max false" ]
}

@test "architecture: what reads a tenant's files or an unmerged change for an issue has no key, and what writes the issue runs only main" {
  rule "In tenant-issues.yml the job 'compare' has no key, and only 'issue' can write" "A stranger's file or pull request must never write to a tenant's repository" \
    "Hand over a file, and read it as a stranger's text (readResult in cli/internal/tenants/compare.go)"
  f="$INFRA/.github/workflows/tenant-issues.yml"
  [ "$(yq '.jobs[] | select((.. | select(tag == "!!str")) | test("secrets\\.")) | key' "$f" | sort -u | paste -sd' ' -)" = "changes fetch issue" ]
  [ "$(yq '.jobs[] | select(.steps[].with.install_args // "" | test("(^| )go( |$)")) | key' "$f" | sort -u | paste -sd' ' -)" = "cli compare" ]
  # Our own token never writes, and the App's only issues, in one repository.
  none "$(yq '.jobs[].permissions[] | select(. != "read")' "$f")"
  [ "$(yq '.jobs[] | select(.steps[].with[] == "write") | key' "$f")" = issue ]
  [ "$(yq '.jobs.issue.steps[].with | select(.client-id) | with_entries(select(.key | test("^(permission-|repositories)"))) | keys | join(" ")' "$f")" = "repositories permission-issues" ]
  # Never the pull request's own files: every checkout of this repository is of main.
  checkouts="$(yq '.jobs[].steps[] | select((.uses // "") | test("^actions/checkout@")) | .with | (.ref // .repository)' "$f" | sort -u)"; some "$checkouts"
  none "$(grep -vxE 'main|\$\{\{ github.repository \}\}-deploy' <<<"$checkouts" || true)"
  # Only with the label, and only from a branch of ours. What says so is the pull request's own, so it has no rights.
  for part in "head_repository.full_name == github.repository" "workflow_run.conclusion == 'success'"; do
    P="$part" yq -e '.jobs.cli.if | contains(strenv(P))' "$f"; P="$part" yq -e '.concurrency.group | contains(strenv(P))' "$f"
  done
  f="$INFRA/.github/workflows/announce.yml"
  for part in "head.repo.full_name == github.repository" "labels.*.name, 'announce'"; do P="$part" yq -e '.jobs.announce.if | contains(strenv(P))' "$f"; done
  [ "$(yq -o json -I0 '[.permissions, .jobs.announce.permissions]' "$f")" = '[{},null]' ]; none "$(grep -n 'secrets\.\|uses:' "$f" || true)"
}
