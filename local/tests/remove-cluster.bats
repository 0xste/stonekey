#!/usr/bin/env bats
# Removing a cluster from the hub. kubectl only writes down what it's asked.

@test "Argo CD forgets a removed cluster, so one made again under its name starts empty" {
  export LOG="$BATS_TEST_TMPDIR/log"; mkdir "$BATS_TEST_TMPDIR/bin"; PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  printf '#!/bin/sh\necho "$*" >>"$LOG"\n' >"$BATS_TEST_TMPDIR/bin/kubectl"; chmod +x "$BATS_TEST_TMPDIR/bin/kubectl"
  run "$BATS_TEST_DIRNAME/../scripts/register-cluster.sh" --remove local-acceptance-1; echo "$output"; [ "$status" -eq 0 ]
  secret="$(awk '/delete secret cluster-local-acceptance-1/ { print NR }' "$LOG")"
  forget="$(awk '/-n argocd delete pod -l app.kubernetes.io\/name=argocd-application-controller/ { print NR }' "$LOG")"
  cat "$LOG"; [ -n "$forget" ]; [ "$secret" -lt "$forget" ] # the other way round, it would read the cluster again
}
