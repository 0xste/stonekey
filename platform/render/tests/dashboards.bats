#!/usr/bin/env bats
# Where each of Grafana's dashboards is from (platform/telemetry/dashboards).

setup() { INFRA="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"; D="$INFRA/platform/telemetry/dashboards"; L="$D/vendor/lock.yaml"; }
sum() { { shasum -a 256 "$1" 2>/dev/null || sha256sum "$1"; } | cut -d' ' -f1; }

@test "dashboards: each vendor's is the file it published, for the version we run" {
  [ "$(yq 'keys | .[]' "$L" | sort)" = "$(find "$D"/vendor -name '*.json' -exec basename {} .json \; | sort)" ]
  for n in $(yq 'keys | .[]' "$L"); do
    at() { N="$n" yq ".[strenv(N)].$1 // \"\"" "$L"; }
    [ "$(sum "$D/vendor/$n.json")" = "$(at sha256)" ] || { echo "$n.json was edited: fetch it again with local/scripts/update-dashboard.sh"; false; }
    runs="$(yq '.. | select(tag == "!!map" and has("chart") and has("targetRevision")) | .targetRevision' "$INFRA/platform/hub/addons/$n.yaml" | head -1)"
    [ "$runs" = "$(at chart)" ] || { echo "$n: we run chart $runs, and its dashboard is for $(at chart): local/scripts/update-dashboard.sh $n <tag>"; false; }
    [[ "$(at commit)" =~ ^[0-9a-f]{40}$ ]] || false; [ -n "$(at repo)" ]; [ -n "$(at path)" ]; [ -n "$(at version)" ]; [ "$(at licence)" = Apache-2.0 ]
  done
}

@test "dashboards: each of ours says why it isn't a vendor's" {
  for f in "$D"/{everyone,platform}/*.yaml; do [[ "$(yq '.from // ""' "$f")" == ours* ]] || { echo "${f#"$D/"}: no from:"; false; }; done
}

@test "dashboards: all fit in one ConfigMap, with a name each, and say they are managed in git" {
  GITOPS_DIR="$BATS_TEST_TMPDIR/gitops" NO_COMMIT=1 "$INFRA/platform/render/publish-platform.sh"
  yq 'select(.metadata.name == "grafana-dashboards")' "$BATS_TEST_TMPDIR/gitops/platform/telemetry/grafana.yaml" >"$BATS_TEST_TMPDIR/all.yaml"
  [ "$(wc -c <"$BATS_TEST_TMPDIR/all.yaml")" -lt 900000 ]   # Kubernetes refuses 1 MiB
  [ -z "$(yq '.data[] | from_json | select(.tags | contains(["managed-in-git"]) | not) | .title' "$BATS_TEST_TMPDIR/all.yaml")" ]
  uids="$(yq '.data[] | from_json | .uid' "$BATS_TEST_TMPDIR/all.yaml")"
  [ "$(sort -u <<<"$uids" | grep -c .)" = "$(yq '.data | length' "$BATS_TEST_TMPDIR/all.yaml")" ]
}
