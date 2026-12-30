#!/usr/bin/env bats
# The command that removes every network rule on a hub (local/scripts/open-network.sh), with a stand-in for kubectl.

setup() {
  export LOG="$BATS_TEST_TMPDIR/log"; : >"$LOG"; mkdir "$BATS_TEST_TMPDIR/bin"; PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  cat >"$BATS_TEST_TMPDIR/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$LOG"
case "$*" in
  *"get networkpolicies"*) [ -n "${NONE:-}" ] || printf 'openbao/closed\ntelemetry/grafana\n' ;;
  *"get statefulset"*) echo 1 ;;
  *"wait --for=delete"*) [ -z "${STUCK:-}" ] ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/kubectl"
}
open() { run "$BATS_TEST_DIRNAME/../../../local/scripts/open-network.sh" "$@"; }
changes() { grep -E " (delete|scale|patch|apply|annotate) " "$LOG" || true; }

@test "open-network: says what it would remove, and changes nothing without CONFIRM=yes" {
  open local-mgmt-1; echo "$output"; [ "$status" -eq 0 ]
  [[ "$output" == *openbao/closed* && "$output" == *telemetry/grafana* && "$output" == *CONFIRM=yes* ]] || false; [ -z "$(changes)" ]
}

@test "open-network: stops Argo CD first, which would put them back, and says how to undo it" {
  CONFIRM=yes open local-mgmt-1; echo "$output"; [ "$status" -eq 0 ]
  [ "$(changes)" = "--context kind-local-mgmt-1 -n argocd scale statefulset argocd-application-controller --replicas=0
--context kind-local-mgmt-1 delete networkpolicies --all --all-namespaces" ]
  [[ "$output" == *"kubectl --context kind-local-mgmt-1 -n argocd scale statefulset argocd-application-controller --replicas=1"* ]] || false
  ! grep -v -- "^--context kind-local-mgmt-1 " "$LOG" || false
}

@test "open-network: removes nothing while Argo CD still runs" {
  STUCK=1 CONFIRM=yes open local-mgmt-1; [ "$status" -ne 0 ]; [[ "$output" == *"still runs"* ]] || false; ! grep -q " delete networkpolicies" "$LOG" || false
}

@test "open-network: only for a hub that is named" {
  for c in "" local-dev-1 nowhere; do CONFIRM=yes open $c; echo "$output"; [ "$status" -eq 1 ]; [[ "$output" == *"not a local hub"* ]] || false; done; [ ! -s "$LOG" ]
  cd "$BATS_TEST_DIRNAME/../../.."; run make --no-print-directory open-network CONFIRM=yes; echo "$output"; [ "$status" -ne 0 ]; [[ "$output" == *HUB=* ]] || false; [ ! -s "$LOG" ]
}
