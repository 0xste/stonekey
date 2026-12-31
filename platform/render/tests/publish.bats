#!/usr/bin/env bats
# platform/render/publish-platform.sh, run on a copy of this repo's own files. Argo CD applies and prunes
# from its output, so a bad input must stop it before the GitOps repo changes.

setup() {
  INFRA="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
  R="$BATS_TEST_TMPDIR/repo"; mkdir -p "$R/platform" "$R/tenant" "$R/local"
  cp -R "$INFRA"/platform/{render,bootstrap,hub,cluster-api,clusters,workload,inventory,telemetry,tetragon} "$R/platform/"
  cp -R "$INFRA/tenant/apis" "$R/tenant/"
  cp -R "$INFRA"/local/{emulators,kind,machines,scripts,storage,values} "$R/local/"
  export GITOPS_DIR="$BATS_TEST_TMPDIR/gitops"
  cp -R "$INFRA/capabilities" "$R/"
  unset INVENTORY REGIONS REGISTRY NO_COMMIT ARGOCD_EXTRA_VALUES CROSSPLANE_EXTRA_VALUES
  xrds="$R/platform/hub/crossplane/xrds"
}

publish() { run "$R/platform/render/publish-platform.sh"; }

# Fails with this message, and leaves the GitOps repo as it was.
refuses() {
  mkdir -p "$GITOPS_DIR/platform"; echo keep >"$GITOPS_DIR/platform/before"
  NO_COMMIT=1 publish
  [ "$status" -ne 0 ] || { echo "published"; return 1; }
  [[ "$output" == *"$1"* ]] || { echo "$output"; return 1; }
  [ "$(find "$GITOPS_DIR" -type f)" = "$GITOPS_DIR/platform/before" ]
}

@test "the gateway has two copies, and only one may leave at a time" {
  got="$(yq -N 'select(.kind == "EnvoyProxy") | .spec.provider.kubernetes | [.envoyDeployment.replicas, .envoyPDB.maxUnavailable] | join(" ")' "$BATS_TEST_DIRNAME/../../workload/gateway/gateway.yaml" | xargs)"
  [ "$got" = "2 1" ] || { echo "copies, and how many may leave: $got"; false; }
}

@test "publish: one bot commit per change, and files removed here are removed there" {
  echo '{ apiVersion: v1, kind: ConfigMap, metadata: { name: old } }' >"$R/platform/workload/old.yaml"
  publish; echo "$output"; [ "$status" -eq 0 ]
  [ -f "$GITOPS_DIR/platform/workload/old.yaml" ]
  [ "$(git -C "$GITOPS_DIR" log -1 --format=%an)" = stonekey-bot ]
  n="$(git -C "$GITOPS_DIR" rev-list --count HEAD)"
  publish; [ "$status" -eq 0 ]
  [ "$(git -C "$GITOPS_DIR" rev-list --count HEAD)" = "$n" ]
  rm "$R/platform/workload/old.yaml"
  publish; [ "$status" -eq 0 ]
  [ ! -e "$GITOPS_DIR/platform/workload/old.yaml" ]
  [ "$(git -C "$GITOPS_DIR" rev-list --count HEAD)" = $((n + 1)) ]
}

@test "publish: only local clusters get an identity on the local hub" {
  NO_COMMIT=1 publish; [ "$status" -eq 0 ]
  want="$(yq '.clusters[] | select(.provider == "kind" and .role != "mgmt") | .cluster + ".yaml"' "$R/platform/inventory/clusters.yaml" | sort)"
  [ "$(ls "$GITOPS_DIR/platform/hub/environments")" = "$want" ]
}

@test "publish: telemetry is on by default, and TELEMETRY=off leaves none of it" {
  NO_COMMIT=1 publish; [ "$status" -eq 0 ]
  [ -f "$GITOPS_DIR/platform/telemetry/mimir.yaml" ]; ls "$GITOPS_DIR"/platform/hub/addons/telemetry*.yaml
  TELEMETRY=off NO_COMMIT=1 publish; [ "$status" -eq 0 ]
  [ -f "$GITOPS_DIR/platform/hub/addons/kyverno.yaml" ]; [ -z "$(find "$GITOPS_DIR" -name '*telemetry*')" ]
}

@test "publish: Tetragon is off unless asked for, and never on without telemetry" {
  publish; [ -z "$(find "$GITOPS_DIR" -name '*tetragon*')" ]
  TETRAGON=on publish; [ -f "$GITOPS_DIR/platform/hub/addons/tetragon.yaml" ]; [ -f "$GITOPS_DIR/platform/tetragon/rules.yaml" ]
  TETRAGON=on TELEMETRY=off publish; [ -z "$(find "$GITOPS_DIR" -name '*tetragon*')" ]
}

@test "publish: the way in for agents is off unless asked for, and knows the real admins" {
  export NO_COMMIT=1; f="$GITOPS_DIR/platform/telemetry/agents.yaml"
  publish; [ "$status" -eq 0 ]; [ ! -e "$f" ]
  TELEMETRY_AGENTS=on TELEMETRY=off publish; [ "$status" -eq 0 ]; [ ! -e "$f" ]
  TELEMETRY_AGENTS=on GITHUB_CLIENT_ID=Iv1.abc PLATFORM_ADMINS=alice,bob publish; echo "$output"; [ "$status" -eq 0 ]
  [ "$(yq 'select(.kind == "Deployment") | .spec.template.spec.containers[].env[] | select(.name == "ADMINS") | .value' "$f")" = example-admin,alice,bob ]
}

@test "publish: how long telemetry is kept comes from one file, for each store" {
  keep="$R/platform/inventory/telemetry.yaml"
  printf 'keep: { logs: 31h, traces: 32h, metrics: 33h }\n' >"$keep"
  NO_COMMIT=1 publish; [ "$status" -eq 0 ]
  got() { yq -N 'select(.kind == "Deployment") | .spec.template.spec.containers[0].env[] | select(.name == "retention") | .value' "$GITOPS_DIR/platform/telemetry/$1.yaml"; }
  [ "$(got loki) $(got tempo) $(got mimir)" = "31h 32h 33h" ]
  for f in loki tempo mimir; do   # and each store's own setting reads it
    yq -N 'select(.kind == "ConfigMap") | .data[]' "$GITOPS_DIR/platform/telemetry/$f.yaml" | grep -qE 'retention(_period)?: "\$\{retention\}"'
    grep -q -- '-config.expand-env=true' "$GITOPS_DIR/platform/telemetry/$f.yaml"
  done
  # 0 means forever to all three, and Tempo doesn't know days.
  for bad in 0h 1d '""'; do printf "keep: { logs: 24h, traces: $bad, metrics: 24h }\n" >"$keep"; rm -rf "$GITOPS_DIR"; refuses "telemetry.yaml: keep.traces must be whole hours"; done
}

@test "publish: an app restarts when its settings change, and only then" {
  mark() { yq -N 'select(.kind == "Deployment" or .kind == "DaemonSet") | .spec.template.metadata.annotations."stonekey.xyz/settings"' "$GITOPS_DIR/platform/$1"; }
  export NO_COMMIT=1; dex=hub/emulators/dex/dex.yaml; loki=telemetry/loki.yaml
  publish; [ "$status" -eq 0 ]; d="$(mark $dex)"; l="$(mark $loki)"; [ "${#d}" = 12 ]; [ "${#l}" = 12 ]; [ "$(mark telemetry/audit.yaml | wc -c | tr -d ' ')" = 13 ]
  sed -i.bak 's/skipApprovalScreen: true/skipApprovalScreen: false/' "$R/local/emulators/dex/dex.yaml"; rm "$R/local/emulators/dex/dex.yaml.bak"
  publish; [ "$status" -eq 0 ]; [ "$(mark $dex)" != "$d" ]; [ "$(mark $loki)" = "$l" ]
  # Nothing but the mark is added.
  [ "$(yq -N 'del(.spec.template.metadata.annotations)' "$GITOPS_DIR/platform/$dex" | diff - <(yq -N . "$R/local/emulators/dex/dex.yaml") | wc -l)" -eq 0 ]
}

@test "publish: site values win over the defaults" {
  echo 'server: { replicas: 1, extra: a }' >"$BATS_TEST_TMPDIR/a.yaml"
  echo 'server: { replicas: 2 }' >"$BATS_TEST_TMPDIR/b.yaml"
  ARGOCD_EXTRA_VALUES="$BATS_TEST_TMPDIR/a.yaml $BATS_TEST_TMPDIR/b.yaml" NO_COMMIT=1 publish; [ "$status" -eq 0 ]
  [ "$(yq -o=json -I=0 "$GITOPS_DIR/platform/values/argocd-site.yaml")" = '{"server":{"replicas":2,"extra":"a"}}' ]
}

@test "publish: real GitHub sign-in is added only when set up, with its admins and without the secret" {
  dex() { yq 'select(.kind == "ConfigMap") | .data."config.yaml"' "$GITOPS_DIR/platform/hub/emulators/dex/dex.yaml" | yq "$1"; }
  admins() { yq 'select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.name == "workspaces") | .env[] | select(.name == "ADMINS") | .value' "$GITOPS_DIR/platform/telemetry/grafana.yaml"; }
  NO_COMMIT=1 publish; [ "$status" -eq 0 ]; [ "$(dex '.connectors')" = null ]; [ "$(admins)" = example-admin ]
  GITHUB_CLIENT_ID=Iv1.abc PLATFORM_ADMINS=alice,bob NO_COMMIT=1 publish; echo "$output"; [ "$status" -eq 0 ]
  [ "$(dex '.connectors[0].config | .clientID + " " + .clientSecret + " " + .redirectURI')" = 'Iv1.abc $GITHUB_CLIENT_SECRET http://dex.localhost:5556/callback' ]
  [ "$(dex '.staticPasswords | length')" = 4 ]
  [ "$(admins)" = example-admin,alice,bob ]
  [ "$(yq 'select(.kind == "Deployment") | .spec.template.spec.containers[0].args[] | select(test("allowed-group"))' "$GITOPS_DIR/platform/workload/traffic-map/proxy.yaml" | sed 's/.*=//' | paste -sd, -)" = example-admin,alice,bob ]
  [ "$(yq '.configs.rbac."policy.csv"' "$GITOPS_DIR/platform/values/argocd-values.yaml" | grep -v '^$')" = "g, example-admin, role:admin
g, alice, role:admin
g, bob, role:admin" ]
  for names in "" "alice, role:x" 'a;b'; do GITHUB_CLIENT_ID=Iv1.abc PLATFORM_ADMINS="$names" NO_COMMIT=1 publish; [ "$status" -ne 0 ]; [[ "$output" == *PLATFORM_ADMINS* ]] || false; done
}

@test "publish: the policy for unsigned images refuses, and trusts this machine's key" {
  mkdir -p "$BATS_TEST_TMPDIR/signing"; echo local-key >"$BATS_TEST_TMPDIR/signing/cosign.pub"
  NO_COMMIT=1 publish; [ "$status" -eq 0 ]
  p="$GITOPS_DIR/platform/workload/policies/image-build.yaml"
  [ "$(yq '.spec | .validationActions[] + " " + .failurePolicy + " " + .validationConfigurations.mutateDigest' "$p")" = "Deny Fail false" ]
  [ "$(yq '.spec.attestors[].cosign.key.data' "$p")" = local-key ]
  # Every tenant's namespace, except where the renderer says "reported".
  [ "$(yq '.spec.matchConstraints.namespaceSelector.matchExpressions[] | .key + " " + .operator + " " + (.values // [] | join(","))' "$p" | xargs)" = "stonekey.xyz/tenant Exists stonekey.xyz/unsigned-images NotIn reported" ]
}

@test "publish: whose images are trusted comes from one setting, and a bad one stops everything" {
  f="$R/platform/inventory/platform.yaml"
  yq -i '.repository = "Made-Up/platform"' "$f"
  NO_COMMIT=1 publish; [ "$status" -eq 0 ]
  [ "$(yq '.spec.attestors[].cosign.keyless.identities[] | .issuer + " " + .subject' "$GITOPS_DIR/platform/workload/policies/image-build.yaml")" = \
    "https://token.actions.githubusercontent.com https://github.com/Made-Up/platform/.github/workflows/build.yml@refs/heads/main" ]
  for bad in '""' '"*/*"' '"owner"' '"a/b/c"' '"a/b#c"'; do
    yq -i ".repository = $bad" "$f"; NO_COMMIT=1 publish; [ "$status" -ne 0 ]; [[ "$output" == *"must be <owner>/<name>"* ]] || false
  done
}

@test "refuses: files Argo CD would read but publish would not copy" {
  touch "$R/platform/workload/extra.yml"; refuses "platform/workload/extra.yml: use .yaml"
}

@test "refuses: files that are not cluster objects" {
  f="$R/platform/workload/bad.yaml"
  echo 'just: values' >"$f"; refuses "bad.yaml: document 0 has no apiVersion/kind"
  echo '{ apiVersion: meta.pkg.crossplane.io/v1, kind: Configuration }' >"$f"; refuses "bad.yaml: package metadata"
  echo 'a: [' >"$f"; refuses "bad.yaml: not valid YAML"
}

@test "refuses: a placeholder nobody filled in" {
  echo '{ apiVersion: v1, kind: ConfigMap, data: { url: "http://${SOME_HOST}/" } }' >"$R/platform/workload/bad.yaml"
  refuses 'unsubstituted placeholder: http://${SOME_HOST}/'
}

@test "refuses: a claim API without compositions, and compositions without an API" {
  mkdir "$R/tenant/apis/queue"; refuses "tenant/apis/queue has no compositions"
  rmdir "$R/tenant/apis/queue"
  mkdir "$xrds/queue"; refuses "compositions but no XRD in tenant/apis/queue/"
}

@test "publish: a capability's manifests go to the hub as they are, its form and examples don't" {
  NO_COMMIT=1 publish; [ "$status" -eq 0 ]
  to="$GITOPS_DIR/platform/hub/crossplane/xrds"
  diff -r -x capability.yaml -x examples -x stored-bucket "$R/capabilities/bucket" "$to/bucket"
  diff -r "$R/capabilities/bucket/stored-bucket" "$to/stored-bucket"
  [ -z "$(find "$GITOPS_DIR" -name capability.yaml -o -name examples)" ]
}

@test "refuses: a capability without a definition or compositions, or that takes another's place" {
  c="$R/capabilities/queue"; mkdir "$c"; refuses "capabilities/queue needs definition.yaml and a composition"
  touch "$c/definition.yaml"; refuses "capabilities/queue needs definition.yaml and a composition"
  cp "$R"/capabilities/bucket/{definition,composition}.yaml "$c/"
  mkdir "$c/secret"; refuses "xrds/secret comes from more than one place"
}

@test "refuses: a cluster its storage or region can't serve" {
  i="$R/platform/inventory/clusters.yaml"; cp "$i" "$i.ok"
  yq -i '(.clusters[] | select(.cluster == "local-dev-1")).storage = "nfs"' "$i"; refuses "local-dev-1: unknown storage 'nfs'"
  yq -i '(.clusters[] | select(.cluster == "local-dev-1")).storage = "gcs"' "$i"; refuses "kind clusters support storage s3 or s3-compatible"
  yq -i '(.clusters[] | select(.cluster == "local-dev-1")).storage = "s3-compatible"' "$i"; refuses "S3-compatible server's region"
  cp "$i.ok" "$i"; yq -i '(.clusters[] | select(.cluster == "local-dev-1")).region = "mars"' "$i"; refuses "no kind mapping for region 'mars'"
}

@test "publish: a LOCK doesn't stop the platform's own updates" {
  publish; [ "$status" -eq 0 ]
  echo why >"$GITOPS_DIR/LOCK"
  echo '{ apiVersion: v1, kind: ConfigMap, metadata: { name: new } }' >"$R/platform/workload/new.yaml"
  publish; [ "$status" -eq 0 ]
  [ -f "$GITOPS_DIR/platform/workload/new.yaml" ]; [ -f "$GITOPS_DIR/LOCK" ]
}

@test "publish: Grafana's dashboards go in its own file, and one with a panel that asks nothing is refused" {
  export NO_COMMIT=1; g=telemetry/grafana.yaml; d="$R/platform/telemetry/dashboards/platform/argocd.yaml"
  publish; [ -z "$(find "$GITOPS_DIR" -path '*dashboards*')" ]
  names() { yq 'select(.metadata.name == "grafana-dashboards") | .data | keys | .[]' "$GITOPS_DIR/platform/$g"; }
  names | grep -qx everyone.services.json; names | grep -qx platform.argocd.json
  print() { yq 'select(.kind == "Deployment") | .spec.template.metadata.annotations."stonekey.xyz/settings"' "$GITOPS_DIR/platform/$g"; }
  before="$(print)"; yq -i '.title = "Other"' "$d"; publish; [ "$(print)" != "$before" ]
  yq -i 'del(.panels[0].query)' "$d"; rm -rf "$GITOPS_DIR"; refuses "every panel needs a title"
}

@test "publish: Grafana's alerts go in its own file, and one that doesn't say what to do is refused" {
  export NO_COMMIT=1; a="$R/platform/telemetry/alerts/everyone.yaml"
  publish; [ "$status" -eq 0 ]; [ -z "$(find "$GITOPS_DIR" -path '*alerts*')" ]
  [ "$(yq 'select(.metadata.name == "grafana-alerts") | .data | keys | join(" ")' "$GITOPS_DIR/platform/telemetry/grafana.yaml")" = "everyone.json platform.json" ]
  # A rule asks Mimir, or the store it names. Loki's need to say that one answer is enough.
  asks() { yq 'select(.metadata.name == "grafana-alerts") | .data."platform.json"' "$GITOPS_DIR/platform/telemetry/grafana.yaml" | T="$1" yq -p json '.rules[] | select(.title == strenv(T)) | .data[0] | .datasourceUid + " " + .model.queryType'; }
  [ "$(asks "OpenBao is down or locked")" = "mimir instant" ]; [ "$(asks "OpenBao's backup is late")" = "audit instant" ]
  yq -i 'del(.[0].do)' "$a"; rm -rf "$GITOPS_DIR"; refuses "every alert needs"
}

@test "publish: a service's objectives are in one file, which says what it asks and which the alert follows" {
  export NO_COMMIT=1; d="$R/platform/telemetry/dashboards/everyone/services.yaml"; panel='.panels[] | select(.title == "Allowance left, last 24 hours")'
  asks() { yq 'select(.metadata.name == "grafana-alerts") | .data."everyone.json"' "$GITOPS_DIR/platform/telemetry/grafana.yaml" | yq -p json '.rules[] | select(.title == "The allowance for a day is used up") | .data[0].model.expr'; }
  publish; [ "$status" -eq 0 ]; [ "$(asks)" = "-($(yq "$panel | .query" "$d")) > 0" ]
  # A target is there twice, as a number and in words.
  yq "$panel | .query" "$d" | grep -oE '\(1 - [0-9.]+\), "objective", "[0-9.]+%' | awk -F'[ )"%]+' '{ n++; if (sprintf("%.6g", $3 * 100) != $7) { print; bad = 1 } } END { exit bad || n != 2 }'
  # And both panels mean the same time by "fast".
  [ "$(yq '.panels[] | select(.title == "*last 24 hours") | .query' "$d" | grep -oE 'le="[0-9]+"' | sort | uniq -c | awk '{ print $1 }')" = 2 ]
  sed -i.bak 's/(1 - 0.995)/(1 - 0.9)/' "$d"; rm "$d.bak"; publish; [ "$status" -eq 0 ]; [[ "$(asks)" == *"(1 - 0.9)"* ]] || false
  yq -i "del($panel)" "$d"; rm -rf "$GITOPS_DIR"; refuses "every alert needs"
}

@test "publish: what the platform's alerts ask about the hub is collected there" {
  config="$(yq 'select(.kind == "ConfigMap") | .data."config.yaml"' "$INFRA/platform/telemetry/hub-metrics.yaml")"
  kept="$(yq '.receivers.prometheus.config.scrape_configs[].metric_relabel_configs[] | select(.action == "keep") | .regex' <<<"$config")"
  asked="$(yq '.[].query' "$INFRA/platform/telemetry/alerts/platform.yaml" | grep -oE '(argocd|crossplane|certmanager)_[a-z_]+' | sort -u)"
  for prefix in argocd crossplane certmanager; do grep -q "^${prefix}_" <<<"$asked" || { echo "no alert asks about $prefix"; false; }; done
  for metric in $asked; do grep -qxE "$(paste -sd'|' - <<<"$kept")" <<<"$metric" || { echo "$metric is not collected"; false; }; done
  # Which cluster a deploy is for: those on one that is switched off are left out.
  ! yq '.receivers.prometheus.config.scrape_configs[].metric_relabel_configs[] | select(.action == "labeldrop") | .regex' <<<"$config" | grep -q dest_server || false
  # OpenBao is asked itself, and its backup says when it is done.
  [ "$(yq '[.receivers.http_check.targets[].endpoint, (.service.pipelines.metrics.receivers | contains(["http_check"]))] | join(" ")' <<<"$config")" = "http://openbao.openbao.svc:8200/v1/sys/health true" ]
  yq 'select(.kind == "ConfigMap") | .data."config.yaml"' "$INFRA/platform/telemetry/audit.yaml" | yq '.receivers.file_log.include[]' | grep -qxF '/var/log/pods/openbao_*/upload/*.log'
}

@test "publish: what the hub starts from is filled in from the inventory, and Argo CD never removes it" {
  yq -i '(.clusters[] | select(.cluster == "local-mgmt-1")) |= (.cluster = "hub-x" | .git = "https://git.example/gitops") | (.clusters[] | select(.hub == "local-mgmt-1")).hub = "hub-x"' "$R/platform/inventory/clusters.yaml"
  NO_COMMIT=1 publish; echo "$output"; [ "$status" -eq 0 ]
  root="$GITOPS_DIR/platform/hub/root-apps.yaml"
  [ "$(yq -N 'select(.kind == "Secret") | .stringData.url' "$root")" = https://git.example/gitops ]
  [ "$(yq -N 'select(.kind == "Application") | .metadata.labels."stonekey.xyz/cluster"' "$root")" = hub-x ]
  [ -z "$(grep -rlE 'local-mgmt-1|git-server\.stonekey-system' "$GITOPS_DIR/platform/hub/addons" "$root")" ]
  # Removing one of these would remove every tenant with it.
  [ "$(yq -N '.metadata.annotations."argocd.argoproj.io/sync-options"' "$root" | sort -u)" = Prune=false,Delete=false ]
}

@test "publish: with FROM_GITHUB, also what is delivered on GitHub, next to this machine's" {
  export NO_COMMIT=1; publish; [ "$status" -eq 0 ]; hub="$GITOPS_DIR/platform/hub"; [ ! -e "$hub/from-github.yaml" ]
  url="https://github.com/$(yq .repository "$R/platform/inventory/platform.yaml")"; ! grep -q "$url" "$hub/root-apps.yaml" || false
  FROM_GITHUB=on publish; echo "$output"; [ "$status" -eq 0 ]
  github="$hub/from-github.yaml"
  [ "$(yq -N .metadata.name "$github" | xargs)" = "github-hub-tenants github-tenants github-services github-buckets github-claims" ]
  [ "$(yq -N '.. | select(has("repoURL")) | .repoURL + " " + (.revision // .targetRevision)' "$github" | sort -u)" = "$url deploy" ]
  [ -z "$(yq -N '.spec.generators[] | .. | select(has("directories")) | .directories[].path' "$github" | grep -v '^deploy/clusters/')" ]
  # Two applications can't share a name. A tenant is in one place, but a region's buckets can come from both.
  [ "$(yq -N 'select(.metadata.name == "*buckets") | .spec.template.metadata.name' "$hub/root-apps.yaml" "$github" | sort -u | grep -c buckets)" -eq 2 ]
  for p in platform buckets; do P=$p yq -N 'select(.kind == "AppProject" and .metadata.name == strenv(P)) | .spec.sourceRepos[]' "$hub/root-apps.yaml" | grep -qxF "$url"; done
}

@test "publish: refuses a hub without a git address" {
  yq -i 'del(.clusters[] | select(.role == "mgmt") | .git)' "$R/platform/inventory/clusters.yaml"
  refuses "needs git"
}

@test "publish: a hub gets only the providers its clusters need" {
  packages() { yq -N 'select(.kind == "Provider") | .metadata.name' "$GITOPS_DIR/platform/hub/crossplane/packages/packages.yaml"; }
  NO_COMMIT=1 publish; [ "$status" -eq 0 ]
  packages | grep -qx provider-aws-s3
  [ -z "$(packages | grep -E 'eks|gcp')" ]
  [ -z "$(grep -r 'gcp.m.upbound.io/' "$GITOPS_DIR/platform/hub/crossplane/config")" ]
  # The same one, once a cluster needs it.
  sed -i.bak 's/only-for: gcs/only-for: s3-compatible/' "$R"/platform/hub/crossplane/*/*.yaml; rm "$R"/platform/hub/crossplane/*/*.bak
  NO_COMMIT=1 publish; [ "$status" -eq 0 ]
  packages | grep -qx provider-gcp-storage
}

@test "publish: Crossplane's own rights belong to its own Application only" {
  NO_COMMIT=1 publish; [ "$status" -eq 0 ]
  [ -f "$GITOPS_DIR/platform/crossplane/rights.yaml" ]
  # Under platform/hub another Application would apply them too, and the two would take turns.
  [ -z "$(grep -rl 'compared-with' "$GITOPS_DIR/platform/hub")" ]
}

@test "publish: a hub takes the clusters and buckets that name it, no other hub's" {
  export NO_COMMIT=1
  takes() { # <hub>: its clusters, then where its buckets are
    HUB="$1" GITOPS_DIR="$BATS_TEST_TMPDIR/$1" publish; [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    (cd "$BATS_TEST_TMPDIR/$1/platform/hub/environments" && echo *)
    yq -N 'select(.metadata.name == "buckets" and .kind == "ApplicationSet") | .spec.generators[0].git.directories[].path' "$BATS_TEST_TMPDIR/$1/platform/hub/root-apps.yaml" | xargs -n1
  }
  [ "$(takes hub-production)" = "$(printf '%s\n' "eks-prod-use1.yaml gke-prod-euc1.yaml rke2-prod-euc1.yaml" 'clusters/eks/production/*/_buckets' 'clusters/gke/production/*/_buckets' 'clusters/rke2/production/*/_buckets')" ]
  [ "$(takes hub-other)" = "$(printf '%s\n' "eks-beta-euw1.yaml eks-beta-use1.yaml eks-dev-euw1.yaml rke2-acc-euc1.yaml" 'clusters/eks/beta/*/_buckets' 'clusters/eks/development/*/_buckets' 'clusters/rke2/acceptance/*/_buckets')" ]
  # And the tools for the clouds those clusters are on.
  grep -q provider-gcp-storage "$BATS_TEST_TMPDIR/hub-production/platform/hub/crossplane/packages/packages.yaml"
  ! grep -q 'provider-gcp-storage:' "$BATS_TEST_TMPDIR/hub-other/platform/hub/crossplane/packages/packages.yaml" || false
  HUB=nobody refuses "no cluster has hub: nobody"
}

@test "publish: a cluster can leave out telemetry and Tetragon, and nothing that protects tenants" {
  export NO_COMMIT=1; i="$R/platform/inventory/clusters.yaml"; cp "$i" "$i.ok"
  without() { cp "$i.ok" "$i"; W="$1" yq -i '(.clusters[] | select(.cluster == "local-dev-1")).without = [strenv(W)]' "$i"; }
  without telemetry; TETRAGON=on publish; [ "$status" -eq 0 ]
  # Which add-ons a cluster with that label doesn't get.
  skips() { L="stonekey.xyz/without-$1" yq -N 'select(.kind == "ApplicationSet" and (.spec.generators[].clusters.selector.matchExpressions[] | select(.key == strenv(L) and .operator == "DoesNotExist"))) | .metadata.name' \
    "$GITOPS_DIR"/platform/hub/addons/*.yaml | sort | xargs; }
  [ "$(skips telemetry)" = "cluster-metrics telemetry-collector tetragon" ]; [ "$(skips tetragon)" = tetragon ]
  rm -rf "$GITOPS_DIR"
  for a in cilium kyverno secrets-store envoy-gateway telemetri; do without "$a"; refuses "can't leave out '$a', only: telemetry tetragon"; done
}

@test "publish: never for a real hub, while the files have local test tokens in them" {
  HUB=hub-production publish
  [ "$status" -ne 0 ]; [[ "$output" == *"hub-production is not a local hub"* ]] || false
  [ ! -e "$GITOPS_DIR" ]
}

@test "publish: the hub makes a local cluster only when asked, keeps it, and deletes it only when asked" {
  c=local-acceptance-1; f="$GITOPS_DIR/platform/clusters/$c.yaml"
  publish; echo "$output"; [ "$status" -eq 0 ]; [ ! -e "$f" ]
  START=$c publish; [ "$status" -eq 0 ]; [ -f "$f" ]
  publish; [ "$status" -eq 0 ]; [ -f "$f" ]
  STOP=$c publish; [ "$status" -eq 0 ]; [ ! -e "$f" ]
}

@test "clusters: a row becomes a cluster of the class, at its version and image" {
  run "$R/platform/render/clusters.sh" local-acceptance-1; echo "$output"; [ "$status" -eq 0 ]
  top() { yq -N "select(.kind == \"Cluster\") | .spec.topology | $1" <<<"$output"; }
  v="v$(yq '.clusters[] | select(.cluster == "local-acceptance-1") | .kubernetes' "$R/platform/inventory/clusters.yaml")"
  [ "$(top .version)" = "$v" ]
  [ "$(top '.variables[] | select(.name == "image") | .value')" = "$(V="$v" yq '.[strenv(V)]' "$R/local/machines/images.yaml")" ]
  # The platform's machines before the tenants', as that is the order they are upgraded in.
  [ "$(top '[.workers.machineDeployments[].class] | join(" ")')" = "platform tenant" ]
}

@test "clusters: the class keeps tenants off the platform's machines, and another content gets another name" {
  class() { "$R/platform/render/clusters.sh"; }
  [ "$(class | yq -N 'select(.kind == "KubeadmConfigTemplate" and (.spec.template.spec.joinConfiguration.nodeRegistration.taints | length) > 0) | .metadata.name' | grep -c '^local-platform-')" = 1 ]
  [ "$(class | yq -N 'select(.kind == "KubeadmControlPlaneTemplate") | .spec.template.spec.kubeadmConfigSpec.files[] | select(.path == "/etc/kubernetes/audit/policy.yaml") | .content' | yq -o=json)" = "$(yq -o=json "$R/local/kind/audit-policy.yaml")" ]
  names() { class | yq -N 'select(.kind != "ClusterClass") | .metadata.name' | sort; }
  # Every template the class asks for is there.
  [ "$(class | yq -N 'select(.kind == "ClusterClass") | explode(.) | .. | select(has("templateRef")) | .templateRef | .kind + "/" + .name' | sort -u)" = "$(class | yq -N 'select(.kind | test("Template$")) | .kind + "/" + .metadata.name' | sort -u)" ]
  [ "$(class | yq -N 'select(.kind == "DevClusterTemplate") | .spec.template.spec.backend.docker.loadBalancer.customHAProxyConfigTemplateRef.name')" = "$(class | yq -N 'select(.kind == "ConfigMap") | .metadata.name')" ]
  before="$(names)"; [ "$before" = "$(names)" ]
  echo '# changed' >>"$R/local/kind/audit-policy.yaml"; [ -z "$(comm -12 <(echo "$before") <(names))" ]
}

@test "clusters: nothing of a load balancer answers on the ports that are open to other networks" {
  conf="$("$R/platform/render/clusters.sh" | yq -N 'select(.kind == "ConfigMap") | .data.value')"
  port="$("$R/platform/render/clusters.sh" | yq -N 'select(.kind == "DevClusterTemplate") | .spec.template.spec.controlPlaneEndpoint.port')"
  [ "$(grep -c '^ *bind ' <<<"$conf")" = 1 ]; [ "$port" != 6443 ]; [ "$port" != 8404 ]; ! grep -q stats <<<"$conf" || false
}

@test "clusters: a cluster survives a restart that gives its containers other addresses" {
  class() { "$R/platform/render/clusters.sh" | yq -N "$1"; }
  # Reached by name, and that name is in the certificate.
  host='.spec.patches[].definitions[].jsonPatches[] | select(.path == "/spec/template/spec/controlPlaneEndpoint/host") | .valueFrom.template'
  san='.spec.patches[].definitions[].jsonPatches[] | select(.path | test("certSANs")) | .valueFrom.template'
  [ "$(class "select(.kind == \"ClusterClass\") | $host")" = "{{ .builtin.cluster.name }}-lb" ]
  [ "$(class "select(.kind == \"ClusterClass\") | $san")" = "{{ .builtin.cluster.name }}-lb" ]
  # The load balancer looks for the control plane by name too.
  conf="$(class 'select(.kind == "ConfigMap") | .data.value')"
  grep -q 'JoinHostPort \$server ' <<<"$conf"; ! grep -q 'backend.Address' <<<"$conf" || false
  # A machine with another address makes its certificate again from this file, or has none.
  class 'select(.kind == "KubeadmControlPlaneTemplate") | .spec.template.spec.kubeadmConfigSpec.postKubeadmCommands[]' | grep -q '>/kind/kubeadm.conf$'
}

@test "clusters: Argo CD leaves the order of deleting a cluster to Cluster API" {
  yq -e 'select(.metadata.name == "clusters") | .spec.syncPolicy.syncOptions[] | select(. == "PrunePropagationPolicy=background")' "$R/platform/hub/addons/cluster-api.yaml"
}

@test "clusters: refuses a version that isn't exact, has no image, or a cluster it doesn't make" {
  inv="$R/platform/inventory/clusters.yaml"
  no() { run "$R/platform/render/clusters.sh" "$1"; [ "$status" -ne 0 ] && [[ "$output" == *"$2"* ]] || { echo "$output"; return 1; }; }
  no local-dev-1 "must be an exact version"
  no local-mgmt-1 "must be an exact version"
  set_version() { V="$1" yq -i '(.clusters[] | select(.cluster == "local-acceptance-1") | .kubernetes) = strenv(V)' "$inv"; }
  set_version 1.35; no local-acceptance-1 "must be an exact version"
  set_version 1.99.0; no local-acceptance-1 "no machine image for Kubernetes 1.99.0"
}

@test "clusters: make uses the hub only for a cluster whose row has a version" {
  plan() { MAKEFLAGS='' make -n -C "$INFRA" cluster down CLUSTER="$1"; }
  run plan local-acceptance-1; [[ "$output" == *START=* && "$output" == *STOP=* && "$output" != *"kind delete"* && "$output" != *"kind create"* ]] || { echo "$output"; false; }
  run plan local-dev-1; [[ "$output" != *START=* && "$output" != *STOP=* && "$output" == *"kind delete"* && "$output" == *"kind create"* ]] || { echo "$output"; false; }
}

@test "clusters: the hub can't be deleted while it has clusters it made" {
  guard() { run "$R/local/scripts/hub-made-clusters.sh"; }
  publish; guard; [ "$status" -eq 0 ]
  START=local-acceptance-1 publish; guard; [ "$status" -eq 1 ]; [[ "$output" == *"made local-acceptance-1,"* ]] || false
}

@test "Cluster API: every part has processor time of its own and ten seconds to answer" {
  got="$(yq -N 'select(.kind == "*Provider") | .spec.patches[0].patch | from_yaml | map(.path + "=" + (.value.requests.cpu // .value | tostring)) | join(" ")' \
    "$BATS_TEST_DIRNAME/../../cluster-api/providers.yaml" "$BATS_TEST_DIRNAME/../../../local/machines/docker.yaml" | grep .)"
  [ "$(grep -c '/resources=100m .*/livenessProbe/timeoutSeconds=10 .*/readinessProbe/timeoutSeconds=10$' <<<"$got")" = 4 ] || { echo "$got"; false; }
}
