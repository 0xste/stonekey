#!/usr/bin/env bats
# Signing in to Grafana as it runs on the local hub (platform/telemetry, local/emulators/dex): the real Grafana and Dex, in
# containers with the manifests' own settings. Stand-ins: the Kubernetes API (a file with the tenants' namespaces), and Loki,
# which answers with the tenant it was asked for.

setup() {
  INFRA="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"; M="$INFRA/platform/telemetry/grafana.yaml"
  RUNTIME="${KIND_EXPERIMENTAL_PROVIDER:-docker}"; n="sk-grafana-$$"; T="$BATS_TEST_TMPDIR"; chmod 755 "$T"
}
teardown() { "$RUNTIME" rm -f "$n" "$n-dex" "$n-workspaces" >/dev/null 2>&1 || true; }

pod='select(.kind == "Deployment") | .spec.template.spec'
settings() { yq "$pod | .containers[] | select(.name == \"$1\") | .env[] | .name + \"=\" + .value" "$M" >"$T/$1.env"; }
viewers() { # <namespace> <viewers> ...: what the API answers
  { echo "apiVersion: v1"; echo "items:"
    while [ $# -gt 0 ]; do printf -- '- metadata:\n    annotations:\n      other: x\n%s    labels:\n      stonekey.xyz/tenant: %s\n    name: %s\n' "${2:+      stonekey.xyz/viewers: $2
}" "$1" "$1"; shift 2; done; echo "kind: NamespaceList"; } >"$T/namespaces"; "$RUNTIME" cp "$T/namespaces" "$n-workspaces:/tmp/api" >/dev/null; }
# The workspaces of whoever signs in, the way a browser does it.
workspaces_of() { # <person>
  local jar="$T/jar"; rm -f "$jar"
  "$RUNTIME" exec -e WHO="$1@example.com" "$n" sh -c 'j=/tmp/jar; rm -f $j; c() { curl -s -L -m 10 -c $j -b $j "$@"; }
    form="$(c http://localhost:3000/login/generic_oauth | sed -n "s/.*action=\"\([^\"]*\)\".*/\1/p" | head -1 | sed "s/&amp;/\&/g")"
    c -o /dev/null --data-urlencode "login=$WHO" -d password=local-only "http://dex.localhost:5556$form"
    c http://localhost:3000/api/user/orgs' | grep -oE '"name":"[^"]*","role":"[^"]*"' | sed 's/"name":"//; s/","role":"/ /; s/"$//' | sort | paste -sd, - || true
}
# A request to Loki through Grafana, as whoever signed in last.
asks() { "$RUNTIME" exec "$n" curl -s -m 10 -b /tmp/jar "$@" "http://localhost:3000/api/datasources/proxy/uid/${source:-loki}/loki/api/v1/labels"; }
until_is() { for _ in $(seq 20); do got="$(workspaces_of "$1")"; [ "$got" != "$2" ] || return 0; sleep 2; done; echo "$1: '$got', not '$2'"; "$RUNTIME" logs "$n-workspaces" 2>&1 | tail -3; "$RUNTIME" logs "$n" 2>&1 | grep -i oauth | tail -3; return 1; }

@test "grafana: people land in the workspaces of the tenants that list them, and nobody else gets in" {
  settings grafana; settings workspaces
  yq 'select(.kind == "ConfigMap") | .data."workspaces.sh"' "$M" >"$T/workspaces.sh"
  yq 'select(.kind == "ConfigMap") | .data."config.yaml"' "$INFRA/local/emulators/dex/dex.yaml" >"$T/dex.yaml"; chmod 644 "$T"/*
  image="$(yq "$pod | .containers[] | select(.name == \"grafana\") | .image" "$M")"
  GITOPS_DIR="$T/gitops" NO_COMMIT=1 "$INFRA/platform/render/publish-platform.sh"
  map() { N="$1" yq 'select(.kind == "ConfigMap" and .metadata.name == strenv(N))' "$T/gitops/platform/telemetry/grafana.yaml"; }
  mkdir "$T/dashboards"; map grafana-dashboards >"$T/dash.yaml"
  for f in $(yq '.data | keys | .[]' "$T/dash.yaml"); do F="$f" yq '.data[strenv(F)]' "$T/dash.yaml" >"$T/dashboards/$f"; done; chmod -R a+rX "$T/dashboards"
  mkdir "$T/alerts"; map grafana-alerts >"$T/alerts.yaml"
  for f in everyone platform; do F="$f.json" yq '.data[strenv(F)]' "$T/alerts.yaml" >"$T/alerts/$f.json"; done; chmod -R a+rX "$T/alerts"
  # Read-only but for the folders the manifest mounts, as on a cluster. No file can be copied in then, so the password is a value.
  folders="$(yq "$pod | .containers[] | select(.name == \"grafana\") | .volumeMounts[] | select(.readOnly != true) | \"--tmpfs \" + .mountPath + \":uid=472,exec\"" "$M" | xargs)"
  sed -i.bak '/PASSWORD__FILE/d' "$T/grafana.env"
  # shellcheck disable=SC2086
  "$RUNTIME" run -d --name "$n" --read-only $folders --add-host dex.localhost:127.0.0.1 --add-host loki:127.0.0.1 --env-file "$T/grafana.env" -e GF_SECURITY_ADMIN_PASSWORD=test-only "$image" >/dev/null
  "$RUNTIME" create --name "$n-dex" --network "container:$n" --entrypoint dex "$(yq 'select(.kind == "Deployment") | .spec.template.spec.containers[0].image' "$INFRA/local/emulators/dex/dex.yaml")" serve /dex.yaml >/dev/null
  "$RUNTIME" cp "$T/dex.yaml" "$n-dex:/dex.yaml"; "$RUNTIME" start "$n-dex" >/dev/null
  # Answers the two requests the script makes, after checking the token. The password is in the Secret already.
  printf 'apiVersion: v1\ndata:\n  password: %s\nkind: Secret\n' "$(printf test-only | base64)" >"$T/secret"; chmod 644 "$T/secret"
  printf '%s\n' '#!/bin/sh' 'read -r ask; t=; while read -r h; do h="$(printf %s "$h" | tr -d "\r")"; [ -n "$h" ] || break; case "$h" in "Authorization: Bearer test") t=1 ;; esac; done' \
    'case "$t$ask" in "1GET /api/v1/namespaces?labelSelector=stonekey.xyz/tenant "*) printf "HTTP/1.0 200 OK\r\n\r\n"; cat /tmp/api ;; "1GET /api/v1/namespaces/telemetry/secrets/grafana-admin "*) printf "HTTP/1.0 200 OK\r\n\r\n"; cat /secret ;; *) printf "HTTP/1.0 403 No\r\n\r\n" ;; esac' >"$T/api.sh"
  printf '%s\n' '#!/bin/sh' 'read -r ask; of=; while read -r h; do h="$(printf %s "$h" | tr -d "\r")"; [ -n "$h" ] || break; case "$h" in [Xx]-[Ss]cope*) of="$of[${h#*: }]" ;; esac; done' \
    'printf "HTTP/1.0 200 OK\r\nContent-Type: application/json\r\n\r\n{\"asked\":\"%s\"}" "$of"' >"$T/loki.sh"
  mkdir "$T/sa"; echo test >"$T/sa/token"; : >"$T/sa/ca.crt"; chmod 755 "$T/api.sh" "$T/loki.sh" "$T/sa"
  "$RUNTIME" create --name "$n-workspaces" --network "container:$n" --tmpfs /admin:uid=472 --env-file "$T/workspaces.env" -e G=http://localhost:3000 -e EVERY=1 -e SA=/sa -e KUBE=http://localhost:8001 --entrypoint sh "$image" \
    -c 'nc -lk -p 8001 -e /api.sh & nc -lk -p 3100 -e /loki.sh & exec sh /workspaces.sh' >/dev/null
  for f in secret dashboards alerts workspaces.sh api.sh loki.sh sa; do "$RUNTIME" cp "$T/$f" "$n-workspaces:/$f"; done
  viewers example-org--one example-owner,example-org:payments example-org--two example-owner example-org--three ""
  "$RUNTIME" start "$n-workspaces" >/dev/null

  for _ in $(seq 90); do ! "$RUNTIME" exec "$n-workspaces" test -e /tmp/ready || break; sleep 1; done   # Grafana's first start is slow
  until_is owner "example-org--one Editor,example-org--two Editor"
  until_is member "example-org--one Editor"          # through their team
  # Asking for another tenant's data, by its name or its workspace, gets them only their own.
  [ "$(asks)" = '{"asked":"[example-org--one]"}' ]
  [ "$(asks -H 'X-Scope-OrgID: example-org--two')" = '{"asked":"[example-org--one]"}' ]
  ! asks -H 'X-Grafana-Org-Id: 4' | grep -q two || false; ! asks -H 'X-Grafana-Org-Id: 1' | grep -q asked || false
  ! source=audit asks | grep -q asked || false   # who signed in and who touched a secret
  until_is admin "platform Admin"
  [ "$(source=audit asks)" = '{"asked":"[audit]"}' ]
  [ "$(asks)" = '{"asked":"[platform|example-org--one|example-org--two|example-org--three]"}' ]
  [ -z "$(workspaces_of stranger)" ]
  # A tenant gets the dashboards for everyone, and the platform team all of them.
  dashboards_in() { "$RUNTIME" exec "$n" curl -s -u admin:test-only -H "X-Grafana-Org-Id: $1" 'http://localhost:3000/api/search?type=dash-db' | grep -oE '"uid":"[^"]*"' | cut -d'"' -f4 | sort | xargs; }
  lists() { for _ in $(seq 30); do [ "$(dashboards_in "$1")" != "$2" ] || return 0; sleep 1; done; echo "workspace $1: '$(dashboards_in "$1")', not '$2'"; return 1; }   # its search lags behind
  lists 3 "stonekey-runtime-security stonekey-services"   # the first tenant's, as Grafana numbers them
  lists 1 "$(yq -p json -N .uid "$T"/dashboards/*.json | sort | xargs)"
  # Grafana keeps the links between logs and traces, in a tenant's workspace and the platform's.
  settings_in() { "$RUNTIME" exec "$n" curl -s -u admin:test-only -H "X-Grafana-Org-Id: $1" "http://localhost:3000/api/datasources/uid/$2"; }
  for w in 1 3; do
    [ "$(settings_in $w loki | yq -p json -o yaml '.jsonData.derivedFields[].datasourceUid' | xargs)" = "tempo tempo" ]
    [ "$(settings_in $w tempo | yq -p json -o yaml '.jsonData.tracesToLogsV2.datasourceUid')" = loki ]
  done
  # And so with alerts. The platform team doesn't get every tenant's again.
  rules_in() { "$RUNTIME" exec "$n" curl -s -u admin:test-only -H "X-Grafana-Org-Id: $1" http://localhost:3000/api/v1/provisioning/alert-rules | grep -oE '"ruleGroup":"[^"]*"' | cut -d'"' -f4 | sort | uniq -c | xargs; }
  [ "$(rules_in 3)" = "$(yq length "$INFRA/platform/telemetry/alerts/everyone.yaml") everyone" ]
  [ "$(rules_in 1)" = "$(yq length "$INFRA/platform/telemetry/alerts/platform.yaml") platform" ]

  viewers example-org--one example-org:payments example-org--two example-owner   # one repository drops them
  until_is owner "example-org--two Editor"
  [ -z "$(workspaces_of stranger)" ]
}
