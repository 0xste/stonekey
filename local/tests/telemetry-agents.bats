#!/usr/bin/env bats
# The sign-in for agents (platform/telemetry/agents.yaml) as it runs on the local hub: the real nginx, oauth2-proxy and Dex, with the
# manifests' own settings and the made-up people. A stand-in for the Kubernetes API answers with the tenants' namespaces.
setup() { INFRA="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"; RUNTIME="${KIND_EXPERIMENTAL_PROVIDER:-docker}"; n="sk-agents-$$"; T="$BATS_TEST_TMPDIR"; P="$INFRA/platform/telemetry/agents.yaml"; }
teardown() { "$RUNTIME" rm -f "$n-door" "$n-members" "$n-proxy" "$n-dex" "$n" >/dev/null 2>&1 || true; "$RUNTIME" volume rm "$n" >/dev/null 2>&1 || true; }

pod='select(.kind == "Deployment") | .spec.template.spec'
part() { yq "$pod | .containers[] | select(.name == \"$1\") | $2" "$P"; }
config() { F="$2" yq 'select(.kind == "ConfigMap") | .data[strenv(F)]' "$1"; }
viewers() { # <namespace> <viewers> ...: what the API answers
  { echo "apiVersion: v1"; echo "items:"
    while [ $# -gt 0 ]; do printf -- '- metadata:\n    annotations:\n      other: x\n%s    labels:\n      stonekey.xyz/tenant: %s\n    name: %s\n' "${2:+      stonekey.xyz/viewers: $2
}" "$1" "$1"; shift 2; done; echo "kind: NamespaceList"; } >"$T/namespaces"; "$RUNTIME" cp "$T/namespaces" "$n:/tmp/api" >/dev/null; }
# Signs in at Dex, as a browser and an agent do together. Another tool's client and secret give a token for that tool.
token() { # <person> [client] [secret] [way back]
  "$RUNTIME" exec -e WHO="$1@example.com" -e ID="${2:-telemetry-agents}" -e SECRET="${3:-}" -e BACK="${4:-http://localhost:9999/callback}" "$n" sh -c 'j=/tmp/jar; rm -f $j; d=http://dex.localhost:5556
    c() { curl -s -L -m 10 -c $j -b $j "$@"; }
    form="$(c "$d/auth?client_id=$ID&redirect_uri=$BACK&response_type=code&scope=openid+profile+groups&state=x" | sed -n "s/.*action=\"\([^\"]*\)\".*/\1/p" | head -1 | sed "s/&amp;/\&/g")"
    code="$(c -o /dev/null -w "%{url_effective}" --data-urlencode "login=$WHO" -d password=local-only "$d$form" | sed -n "s/.*[?&]code=\([^&]*\).*/\1/p")"
    curl -s -m 10 -d grant_type=authorization_code -d "client_id=$ID" ${SECRET:+-d "client_secret=$SECRET"} -d "code=$code" -d "redirect_uri=$BACK" "$d/token"' | sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p'
}
ask() { "$RUNTIME" exec "$n" curl -s -m 10 -w ' %{http_code}' "${@:2}" "http://127.0.0.1:8080/$1/mcp" | tr -d '\n'; } # <tenant> [curl's options]
as() { ask "$2" -H "Authorization: Bearer $(token "$1")" "${@:3}"; } # <person> <tenant> [curl's options]
gets() { [[ "$1" == *" $2" ]] || { echo "got '$1', not $2"; "$RUNTIME" logs "$n-door" 2>&1 | tail -3; "$RUNTIME" logs "$n-proxy" 2>&1 | tail -3; return 1; }; }

@test "agents: who belongs to a tenant is worked out as for Grafana" {
  tenants() { sed -n '/^tenants() {/,/^}/p'; }
  got="$(config "$P" members.sh | tenants)"; [ -n "$got" ]
  [ "$got" = "$(config "$INFRA/platform/telemetry/grafana.yaml" workspaces.sh | tenants)" ]
}

@test "agents: people reach their own tenants' addresses, and nobody else does" {
  # Everything shares one network, where Dex has the names it has on a cluster.
  "$RUNTIME" run -d --name "$n" -u 0 --add-host dex.localhost:127.0.0.1 --add-host dex.dex.svc.cluster.local:127.0.0.1 --entrypoint sh "$(yq 'select(.kind == "Deployment" and .metadata.name == "grafana") | .spec.template.spec.containers[0].image' "$INFRA/platform/telemetry/grafana.yaml")" \
    -c 'until [ -e /api.sh ]; do sleep 1; done; exec nc -lk -p 8001 -e /api.sh' >/dev/null
  printf '%s\n' '#!/bin/sh' 'read -r ask; t=; while read -r h; do h="$(printf %s "$h" | tr -d "\r")"; [ -n "$h" ] || break; case "$h" in "Authorization: Bearer test") t=1 ;; esac; done' \
    'case "$t$ask" in "1GET /api/v1/namespaces?labelSelector=stonekey.xyz/tenant "*) printf "HTTP/1.0 200 OK\r\n\r\n"; cat /tmp/api ;; *) printf "HTTP/1.0 403 No\r\n\r\n" ;; esac' >"$T/api.sh"
  viewers example-org--one example-owner,example-org:payments example-org--two example-own,example-org:pay,example-owner-2,other-org:payments example-org--three ""
  chmod 755 "$T/api.sh"; "$RUNTIME" cp "$T/api.sh" "$n:/api.sh"
  # Tokens last 30 seconds here, so one can expire.
  config "$INFRA/local/emulators/dex/dex.yaml" config.yaml | yq '.expiry.idTokens = "30s"' >"$T/dex.yaml"
  config "$P" default.conf >"$T/default.conf"; config "$P" members.sh >"$T/members.sh"; chmod 644 "$T"/*.yaml "$T"/default.conf "$T"/members.sh
  "$RUNTIME" create --name "$n-dex" --network "container:$n" --entrypoint dex "$(yq "$pod | .containers[0].image" "$INFRA/local/emulators/dex/dex.yaml")" serve /dex.yaml >/dev/null
  "$RUNTIME" cp "$T/dex.yaml" "$n-dex:/dex.yaml"; "$RUNTIME" start "$n-dex" >/dev/null
  mkdir "$T/key" "$T/sa"; head -c 24 /dev/urandom | base64 | tr '+/' '-_' | tr -d '\n' >"$T/key/cookie"; echo test >"$T/sa/token"; : >"$T/sa/ca.crt"; chmod -R a+rX "$T/key" "$T/sa"
  args=(); while IFS= read -r a; do args+=("$a"); done < <(part sign-in '.args[]')
  "$RUNTIME" create --name "$n-proxy" --network "container:$n" "$(part sign-in .image)" "${args[@]}" >/dev/null
  "$RUNTIME" cp "$T/key" "$n-proxy:/key"; "$RUNTIME" start "$n-proxy" >/dev/null
  "$RUNTIME" volume create "$n" >/dev/null
  "$RUNTIME" create --name "$n-members" --network "container:$n" -u 0 -v "$n:/members" -e EVERY=1 -e SA=/sa -e KUBE=http://localhost:8001 -e ADMINS="$(part members '.env[] | select(.name == "ADMINS") | .value')" \
    --entrypoint sh "$(part members .image)" /members.sh >/dev/null
  "$RUNTIME" cp "$T/sa" "$n-members:/sa"; "$RUNTIME" cp "$T/members.sh" "$n-members:/members.sh"; "$RUNTIME" start "$n-members" >/dev/null
  "$RUNTIME" create --name "$n-door" --network "container:$n" -v "$n:/members:ro" --entrypoint sh "$(part front-door .image)" -c "$(part front-door '.command[2]')" >/dev/null
  "$RUNTIME" cp "$T/default.conf" "$n-door:/etc/nginx/conf.d/default.conf"; "$RUNTIME" start "$n-door" >/dev/null

  for _ in $(seq 30); do [[ "$(as owner example-org--one)" != *" 200" ]] || break; sleep 1; done
  [ "$(as owner example-org--one)" = "You are example-owner, and belong to example-org--one. 200" ] || { gets "$(as owner example-org--one)" 200; false; }
  gets "$(as member example-org--one)" 200          # through their team
  gets "$(as admin platform-agents)" 200

  # Someone else's tenant, one that lists nobody or doesn't exist, and names that only look like theirs.
  for t in example-org--two example-org--three example-org--none platform-agents; do for who in owner member stranger; do gets "$(as "$who" "$t")" 403; done; done
  gets "$(as stranger example-org--one)" 403
  gets "$(as admin example-org--one)" 403           # not in its CODEOWNERS

  # No token, one that isn't real, and one for another tool: told where to sign in, and nothing else.
  gets "$(ask example-org--one)" 401
  gets "$(ask example-org--one -H 'Authorization: Bearer nonsense')" 401
  mine="$(token owner)"; [ -n "$mine" ]; other="$(token owner argocd local-only http://localhost:8080/auth/callback)"; [ -n "$other" ]
  gets "$(ask example-org--one -H "Authorization: Bearer $other")" 401
  gets "$(ask example-org--one -H "Authorization: Bearer ${mine%.*}.${other##*.}")" 401   # signed for something else
  at=http://localhost:8000/.well-known/oauth-protected-resource/example-org--one/mcp
  "$RUNTIME" exec "$n" curl -s -D - -o /dev/null http://127.0.0.1:8080/example-org--one/mcp | tr -d '\r' | grep -ixF "WWW-Authenticate: Bearer resource_metadata=\"$at\""
  about="$("$RUNTIME" exec "$n" curl -s "${at/localhost:8000/127.0.0.1:8080}")"
  [ "$(yq -p json '.resource + " " + .authorization_servers[0]' <<<"$about")" = "http://localhost:8000/example-org--one/mcp $(yq .issuer "$T/dex.yaml")" ]

  # Saying who you are, or which Grafana to use, is refused, whoever does it.
  for h in 'X-Name: example-owner' 'X-Teams: example-org:payments' 'X-Forwarded-User: example-owner' 'X-Auth-Request-User: example-owner' 'X-Auth-Request-Preferred-Username: example-owner' \
    'X-Auth-Request-Groups: example-org:payments' 'X-Access-Token: x' 'X-Grafana-Id: x' 'X-Grafana-URL: http://x' 'X-Grafana-Org-Id: 1' 'X-Grafana-API-Key: x' 'X-Grafana-Service-Account-Token: x'; do
    for who in stranger owner; do gets "$(as "$who" example-org--one -H "$h")" 403; done
  done
  gets "$("$RUNTIME" exec "$n" curl -s -w ' %{http_code}' http://127.0.0.1:8080/oauth2/auth)" 404   # and no way around the front door

  gets "$(ask example-org--one -H "Authorization: Bearer $(token owner)")" 200
  # Dropped from CODEOWNERS: out at the next look, with the same sign-in.
  viewers example-org--one example-org:payments
  for _ in $(seq 20); do [[ "$(as owner example-org--one)" == *" 200" ]] || break; sleep 1; done
  gets "$(as owner example-org--one)" 403; gets "$(as member example-org--one)" 200
  # And a token that worked stops when it expires: asked to sign in again, not refused for good.
  old="$(token member)"; gets "$(ask example-org--one -H "Authorization: Bearer $old")" 200; sleep 31
  gets "$(ask example-org--one -H "Authorization: Bearer $old")" 401
  # Who asked for what is written down.
  "$RUNTIME" logs "$n-door" 2>&1 | grep -qE ' 200 "example-owner" example-org--one$'
  "$RUNTIME" logs "$n-door" 2>&1 | grep -qE ' 403 "example-stranger" example-org--one$'
}
