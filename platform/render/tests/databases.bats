#!/usr/bin/env bats
# A team's databases: what the renderer writes for a claim, what it refuses, and how the rest of the platform tells their namespace apart
# (docs/platform/postgres.md). With the platform's real claims. The details are tested in cli/internal/render/postgres_test.go.
load fixtures/service

setup() {
  service; rm "$SVC/claims/bucket.yaml"; export PROVIDERS=kind; dir="$GITOPS_DIR/clusters/kind/development/eu-west/loc-dev"
  yq -i '.environments[] += {"disk": "50Gi"}' "$QUOTAS"
}
# <claim> [spec] [folder]
claim() { local spec="${2:-}"; [ -n "$spec" ] || spec='{}'; mkdir -p "$SVC/${3:-development}/claims"; N="$1" yq -n '{"apiVersion": "platform.stonekey.xyz/v1alpha1", "kind": "Postgres", "metadata": {"name": strenv(N)}, "spec": ({"majorVersion": "18"} * '"$spec"')}' >"$SVC/${3:-development}/claims/$1.yaml"; }
fails_with() { render; echo "$output"; [ "$status" -ne 0 ]; [[ "$output" == *"$1"* ]] || { echo "NOT SAID: $1"; return 1; }; }
valid() { run "$INFRA/platform/render/validate.sh" "$SVC"; }

@test "databases: one for each claim, in a namespace of the platform, with the defaults of its definition" {
  claim orders; claim history '{"resources": {"cpu": "200m", "diskSize": "20Gi"}}'
  render; echo "$output"; [ "$status" -eq 0 ]
  diff <(yq -N '[.kind, .metadata.namespace, .metadata.labels."stonekey.xyz/service", .spec.cluster, .spec.tenant, .spec.name, .spec.majorVersion, .spec.cpu, .spec.memory, .spec.diskSize] | join(" ")' "$dir"/_databases/*.yaml | sort) - <<'LIST'
StoredPostgres stonekey-postgres api loc-dev team--a history 18 200m 512Mi 20Gi
StoredPostgres stonekey-postgres api loc-dev team--a orders 18 100m 512Mi 10Gi
LIST
  for f in "$dir"/_databases/*.yaml; do [ "$(yq .metadata.name "$f")" = "$(basename "$f" .yaml)" ]; done
  # The way to them, and to nothing else.
  [ "$(yq -N 'select(.kind == "CiliumNetworkPolicy") | .spec.egress[] | select(.toPorts[0].ports[0].port == "5432") | .toEndpoints[0].matchLabels | to_entries | map(.value) | join("/")' "$dir/_cluster/tenants/team--a/api.yaml" | sort | xargs)" = \
    "team--a--postgres/history team--a--postgres/orders" ]
}

@test "databases: removing the claim keeps it, with a mark, and claiming it again makes it what it was" {
  claim orders; render; f="$(ls "$dir"/_databases/*.yaml)"; before="$(cat "$f")"
  rm "$SVC/development/claims/orders.yaml"
  render; [ "$status" -eq 0 ]
  [ "$(yq '.metadata.annotations."stonekey.xyz/unclaimed"' "$f")" = true ]; [ ! -e "$dir/team/a/api/claims" ]; [ ! -e "$dir/_cluster/tenants/team--a/api.yaml" ]
  claim orders; render; [ "$status" -eq 0 ]; [ "$(cat "$f")" = "$before" ]
}

@test "databases: none in production, and the message says why and where the claim may be" {
  claim orders '{}' .; fails_with "production refuses Postgres: There are no backups yet"; [[ "$output" == *"such as acceptance/claims/"* ]] || false
  rm "$SVC/claims/orders.yaml"; claim orders '{}' production; fails_with "production refuses Postgres"
  rm "$SVC/production/claims/orders.yaml"; claim orders; render; [ "$status" -eq 0 ]
}

@test "databases: none on a cloud that the form doesn't offer them on" {
  claim orders; PROVIDERS="kind eks" fails_with "Postgres isn't offered on eks"
}

@test "databases count towards the team's limit, claimed or not" {
  claim orders '{"resources": {"diskSize": "30Gi"}}'; render; [ "$status" -eq 0 ]
  claim history '{"resources": {"diskSize": "21Gi"}}'; fails_with "51.0Gi of disk, and may have 50Gi"
  rm "$SVC/development/claims/orders.yaml"; fails_with "51.0Gi of disk, and may have 50Gi"
  claim history '{"resources": {"diskSize": "20Gi"}}'; render; [ "$status" -eq 0 ]
  claim history '{"resources": {"diskSize": "20Gi", "memory": "4Gi"}}'; fails_with "of memory, and may have 2Gi"
  claim history '{"resources": {"diskSize": "10Gi"}}'; fails_with "a disk can't shrink to 10Gi"
}

@test "databases: a setting that isn't known, or that does nothing yet, is refused before the deploy" {
  rm -rf "$SVC/production"; yq -i 'del(.clusters[] | select(.provider == "eks"))' "$INVENTORY"; unset CHART_DIR INVENTORY REGIONS QUOTAS TARGETS_DIR
  cp "$INFRA/tenant/example-service/.stonekey/example-api/values.yaml" "$SVC/values.yaml"; yq -i 'del(.envFrom) | .placement.providers = ["kind"]' "$SVC/values.yaml"
  claim orders; valid; echo "$output"; [ "$status" -eq 0 ]
  while IFS='~' read -r spec said; do
    claim orders "$spec"; valid; [ "$status" -ne 0 ] && [[ "$output" == *"$said"* ]] || { echo "$spec: want $said, got: $output"; return 1; }
  done <<'X'
{"highAvailability": true}~highAvailability
{"highAvailability": false}~highAvailability
{"network": "open"}~network
{"majorVersion": "17"}~majorVersion
{"majorVersion": null}~majorVersion
{"resources": {"diskSize": "ten"}}~diskSize
{"resources": {"cpu": 1}}~cpu
{"resources": {"storageClass": "fast"}}~storageClass
X
}

@test "databases: the rest of the platform tells their namespace from a team's own" {
  cd "$INFRA"
  # Logs and metrics reach the team. Written for the collector, which reads $$ as $.
  rule="$(yq 'select(.kind == "ApplicationSet")' platform/hub/addons/telemetry-collector.yaml | grep -F 'replace_pattern(resource.attributes["tenant.id"]')"; [ -n "$rule" ]
  from="$(sed 's/.*"tenant.id"\], "\(.*\)", .*/\1/; s/\$\$/$/g' <<<"$rule")"
  whose() { sed -E "s/$from/\1/" <<<"$1"; }
  [ "$(whose acme--shop--postgres)" = acme--shop ]
  for other in acme--shop acme--postgres platform acme--shop--postgres-x; do [ "$(whose "$other")" = "$other" ]; done
  # It comes after the line that it corrects.
  grep -A1 'set(resource.attributes\["tenant.id"\], resource' platform/hub/addons/telemetry-collector.yaml | grep -qF replace_pattern
  # A tenant's setup never goes there.
  yq -e 'select(.kind == "AppProject" and .metadata.name == "tenant-setups") | .spec.destinations | contains([{"server": "*", "namespace": "!*--*--*"}])' platform/bootstrap/root-apps.yaml
  # A refused call from a team's own namespace isn't the platform's business. One from a database is.
  from="$(grep -o 'user!~`[^`]*`' platform/telemetry/alerts/platform.yaml | head -1 | sed 's/user!~`\(.*\)`/\1/')"; [ -n "$from" ]
  team() { grep -qxE "$from" <<<"system:serviceaccount:$1"; }
  team acme--shop:api; team my-org--my-shop:api
  for db in acme--shop--postgres:orders cnpg-system:cnpg-manager; do ! team "$db" || { echo "$db counts as a team's"; return 1; }; done
}

@test "databases: Argo CD brings only them to the hub, as an identity of their own, and never because a cluster is gone for a moment" {
  apps="$INFRA/platform/bootstrap/root-apps.yaml"
  [ "$(yq -o json -I0 'select(.kind == "AppProject" and .metadata.name == "databases") | .spec | [.destinations, .clusterResourceWhitelist, .namespaceResourceWhitelist]' "$apps" | grep -vxF '[]')" = \
    '[[{"server":"https://kubernetes.default.svc","namespace":"stonekey-postgres"}],[],[{"group":"platform.stonekey.xyz","kind":"StoredPostgres"}]]' ]
  app() { yq "select(.kind == \"ApplicationSet\" and .metadata.name == \"databases\") | $1" "$apps"; }
  [ "$(app .spec.template.spec.project)" = databases ]; [ "$(app .spec.template.metadata.finalizers)" = null ]
  # Two hubs never take the same cluster, and GitHub's get a name of their own (cli/internal/publish/access.go).
  [ "$(app .spec.template.metadata.name)" = '${HUB}--databases--{{ .name }}' ]
  who="$(yq 'select(.kind == "AppProject" and .metadata.name == "databases") | .spec.destinationServiceAccounts[0].defaultServiceAccount' "$apps")"
  [ "$(yq -N 'select(.kind == "RoleBinding" and .metadata.namespace == "stonekey-postgres") | .subjects[0] | .namespace + ":" + .name' "$INFRA/platform/hub/tenant-deployers.yaml")" = "$who" ]
  [ "$(yq -N -o json -I0 'select(.kind == "Role" and .metadata.namespace == "stonekey-postgres") | .rules' "$INFRA/platform/hub/tenant-deployers.yaml")" = \
    '[{"apiGroups":["platform.stonekey.xyz"],"resources":["storedpostgreses"],"verbs":["get","create","update","patch","delete"]}]' ]
}
