#!/usr/bin/env bats
# make service-off and service-on (local/scripts/service.sh), with a made-up hub. What publishing does with the list: cli/internal/publish.

setup() {
  INFRA="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"; R="$BATS_TEST_TMPDIR/repo"; mkdir -p "$R/local/scripts" "$R/platform" "$R/bin"
  cp "$INFRA/local/scripts/service.sh" "$R/local/scripts/"; cp -R "$INFRA/platform/inventory" "$R/platform/"
  list="$R/.local/services-off"; export RUNS="$R/runs"; printf 'acme--shop/api\nacme--shop/web\n' >"$RUNS"
  # A hub that runs what isn't on the list, once that is published.
  cat >"$R/bin/kubectl" <<'SH'
#!/usr/bin/env bash
[[ "$*" == "--context kind-local-mgmt-1 "* ]] || exit 1
want="$(sed -nE 's#.*namespace=([^,]+),stonekey.xyz/service=([^ ]+) .*#\1/\2#p' <<<"$*")"; grep -xF "${want:-$(cat "$RUNS")}" "$RUNS" || true
SH
  cat >"$R/bin/make" <<'SH'
#!/usr/bin/env bash
[[ "$*" == *publish-platform ]] || exit 1
echo "$FROM_GITHUB $TELEMETRY $TELEMETRY_AGENTS $TETRAGON" >>"$RUNS.with"
printf 'acme--shop/api\nacme--shop/web\n' | grep -vxF "$(sed 's#/#--#' .local/services-off | grep . || echo none)" >"$RUNS" || true
SH
  chmod +x "$R"/bin/*; PATH="$R/bin:$PATH"
}
service() { run "$R/local/scripts/service.sh" "$@"; echo "$output"; }

@test "service: off and on again, one of several, and each is remembered" {
  service off Acme/shop/api; [ "$status" -eq 0 ]; [ "$(cat "$list")" = acme/shop/api ]; [ "$(cat "$RUNS")" = acme--shop/web ]
  service off acme/shop/web; [ "$status" -eq 0 ]; [ "$(wc -l <"$list" | xargs)" = 2 ]
  service on acme/shop/api; [ "$status" -eq 0 ]; [ "$(cat "$list")" = acme/shop/web ]; [ "$(cat "$RUNS")" = acme--shop/api ]
  service on acme/shop/web; [ "$status" -eq 0 ]; [ ! -s "$list" ]
}

@test "service: a name that isn't one changes nothing, and says what there is" {
  for bad in "" api acme/shop acme/shop/gone; do
    service off "$bad"; [ "$status" -ne 0 ]; [[ "$output" == *"isn't running here"*"Running: acme/shop/api acme/shop/web"* ]] || false; [ ! -s "$list" ]
  done
  service on acme/shop/api; [ "$status" -ne 0 ]; [[ "$output" == *"isn't off"* ]] || false
  service off acme/shop/api; service off acme/shop/api; [ "$status" -ne 0 ]; [[ "$output" == *"off already"* ]] || false; [ "$(wc -l <"$list" | xargs)" = 1 ]
}

@test "service: whatever else is published stays as it is" {
  service off acme/shop/api; [ "$(tail -1 "$RUNS.with")" = "off off off off" ]
  mkdir -p "$R/build/gitops/platform/hub" "$R/build/gitops/platform/telemetry"; touch "$R/build/gitops/platform/hub/from-github.yaml"
  service on acme/shop/api; [ "$(tail -1 "$RUNS.with")" = "on on off off" ]
}
