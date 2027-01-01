#!/usr/bin/env bats
# The platform's own nginx (platform/images/nginx), built and asked.

teardown() { "${KIND_EXPERIMENTAL_PROVIDER:-docker}" rm -f "sk-nginx-$$" >/dev/null 2>&1 || true; }

@test "nginx: neither its answers nor its error pages say which version it is" {
  runtime="${KIND_EXPERIMENTAL_PROVIDER:-docker}"; name="sk-nginx-$$"
  "$runtime" build -q -t "$name" "$BATS_TEST_DIRNAME/../../platform/images/nginx" >/dev/null
  "$runtime" run -d --name "$name" "$name" >/dev/null
  ask() { "$runtime" exec "$name" curl -s -i "http://127.0.0.1:8080$1"; }
  for _ in $(seq 20); do ask / | grep -q "200 OK" && break; sleep 0.5; done
  ask / | grep "200 OK"
  ask /nothing-here | grep "404 Not Found"
  for page in / /nothing-here; do run grep -E "nginx/[0-9]" <<<"$(ask "$page")"; echo "$output"; [ "$status" -eq 1 ]; done
}
