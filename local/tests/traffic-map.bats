#!/usr/bin/env bats
# Only platform admins get to the traffic map (platform/workload/traffic-map/proxy.yaml). The shipped settings in the real proxy, with the
# real Dex and the made-up people. A small web server stands in for the map.
setup() { INFRA="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"; RUNTIME="${KIND_EXPERIMENTAL_PROVIDER:-docker}"; n="sk-map-$$"; T="$BATS_TEST_TMPDIR"; P="$INFRA/platform/workload/traffic-map/proxy.yaml"; }
teardown() { "$RUNTIME" rm -f "$n-proxy" "$n-dex" "$n" >/dev/null 2>&1 || true; }

@test "traffic map: a platform admin gets in, and nobody else does" {
  pod='select(.kind == "Deployment") | .spec.template.spec'; curl="$(yq 'select(.kind == "Deployment" and .metadata.name == "grafana") | .spec.template.spec.containers[0].image' "$INFRA/platform/telemetry/grafana.yaml")"
  # Everything shares one network, where the map, Dex and the proxy have the names they have on a cluster.
  "$RUNTIME" run -d --name "$n" -u 0 --add-host dex.localhost:127.0.0.1 --add-host dex.dex.svc.cluster.local:127.0.0.1 --add-host hubble-ui.kube-system.svc.cluster.local:127.0.0.1 --entrypoint sh "$curl" \
    -c 'printf "#!/bin/sh\nwhile read -r l; do [ \${#l} -gt 1 ] || break; done\nprintf \"HTTP/1.0 200 OK\\r\\n\\r\\nthe map\"\n" >/m.sh; chmod +x /m.sh; exec nc -lk -p 80 -e /m.sh' >/dev/null
  yq 'select(.kind == "ConfigMap") | .data."config.yaml"' "$INFRA/local/emulators/dex/dex.yaml" >"$T/dex.yaml"; chmod 644 "$T/dex.yaml"
  "$RUNTIME" create --name "$n-dex" --network "container:$n" --entrypoint dex "$(yq "$pod | .containers[0].image" "$INFRA/local/emulators/dex/dex.yaml")" serve /dex.yaml >/dev/null
  "$RUNTIME" cp "$T/dex.yaml" "$n-dex:/dex.yaml"; "$RUNTIME" start "$n-dex" >/dev/null
  mkdir "$T/key"; "$RUNTIME" run --rm "$(yq "$pod | .initContainers[0].image" "$P")" sh -c "mkdir /key; $(yq "$pod | .initContainers[0].command[2]" "$P"); cat /key/cookie" >"$T/key/cookie"; chmod -R a+rX "$T/key"
  args=(); while IFS= read -r a; do args+=("$a"); done < <(yq "$pod | .containers[0].args[]" "$P")
  "$RUNTIME" create --name "$n-proxy" --network "container:$n" "$(yq "$pod | .containers[0].image" "$P")" "${args[@]}" >/dev/null
  "$RUNTIME" cp "$T/key" "$n-proxy:/key"; "$RUNTIME" start "$n-proxy" >/dev/null
  # What someone sees after signing in, the way a browser does it. The callback's port is the port-forward's.
  sees() { "$RUNTIME" exec -e WHO="$1@example.com" "$n" sh -c 'j=/tmp/$WHO; rm -f $j; c() { curl -s -L -m 10 -c $j -b $j --connect-to localhost:12000:127.0.0.1:4180 "$@"; }
    form="$(c http://localhost:12000/ | sed -n "s/.*action=\"\([^\"]*\)\".*/\1/p" | head -1 | sed "s/&amp;/\&/g")"
    c -w " %{http_code}" --data-urlencode "login=$WHO" -d password=local-only "http://dex.localhost:5556$form" | tail -c 12'; }
  for _ in $(seq 20); do [ "$(sees admin)" != "the map 200" ] || break; sleep 1; done
  [ "$(sees admin)" = "the map 200" ] || { sees admin; "$RUNTIME" logs "$n-proxy" 2>&1 | tail -5; false; }
  for who in owner member stranger; do got="$(sees "$who")"; echo "$who: $got"; [[ "$got" == *" 403" ]] || false; done
  # Without signing in there is only the way to Dex.
  [[ "$("$RUNTIME" exec "$n" curl -s -o /dev/null -w '%{http_code} %{redirect_url}' http://127.0.0.1:4180/)" == "302 http://dex.localhost:5556/auth"* ]] || false
}
