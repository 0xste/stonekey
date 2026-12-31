#!/usr/bin/env bats
# OpenBao as the local hub runs it (local/emulators/openbao), in containers with the manifest's own settings, and the
# script that keeps its key (local/scripts/openbao-key.sh).

setup() {
  INFRA="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"; M="$INFRA/local/emulators/openbao/openbao.yaml"
  RUNTIME="${KIND_EXPERIMENTAL_PROVIDER:-docker}"; n="sk-openbao-$$-$BATS_TEST_NUMBER"
  export KEY_DIR="$BATS_TEST_TMPDIR/key" SECRET="$BATS_TEST_TMPDIR/secret"
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  # Stands in for the hub: one Secret, kept in a file.
  cat >"$BATS_TEST_TMPDIR/bin/kubectl" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *"get secret"*) [ ! -s "$SECRET" ] || base64 <"$SECRET" | tr -d '\n' ;;
  *"create secret"*) for a; do case "$a" in --from-file=unlock.key=*) cp "${a##*=}" "$SECRET" ;; esac; done ;;
esac
SH
  chmod +x "$BATS_TEST_TMPDIR/bin/kubectl"
}
teardown() { "$RUNTIME" rm -f "$n-1" "$n-2" >/dev/null 2>&1 || true; }
key() { PATH="$BATS_TEST_TMPDIR/bin:$PATH" run "$INFRA/local/scripts/openbao-key.sh"; }

@test "openbao: its key is made once, kept, and never shown" {
  key; [ "$status" -eq 0 ]; [ "$(wc -c <"$KEY_DIR/unlock.key" | tr -d ' ')" = 32 ]
  cmp "$KEY_DIR/unlock.key" "$SECRET"; first="$(cksum <"$SECRET")"
  key; [ "$(cksum <"$SECRET")" = "$first" ]
  rm "$SECRET"; key; [ "$(cksum <"$SECRET")" = "$first" ]          # a new hub gets the same key
  rm -r "$KEY_DIR"; key; [ "$(cksum <"$KEY_DIR/unlock.key")" = "$first" ]   # and a lost file comes back from the hub
  head -c 32 /dev/zero >"$KEY_DIR/unlock.key"; key; [ "$status" -ne 0 ]
  grep -q "not the one" <<<"$output"; [ "$(cksum <"$SECRET")" = "$first" ]
}

# The real server, with the manifest's image, user, command and settings. Its files are copied in: a runtime in a VM can't
# mount every folder.
server() { # <number> <key file>
  local d="$BATS_TEST_TMPDIR/$1" pod='select(.kind == "Deployment") | .spec.template.spec'; mkdir -p "$d/openbao" "$d/unlock"
  yq 'select(.kind == "ConfigMap") | .data."openbao.hcl"' "$M" >"$d/openbao/openbao.hcl"; cp "$2" "$d/unlock/unlock.key"
  # What Kubernetes puts in every pod. No API answers here, so signing in with a pod's token is left to the cluster test.
  mkdir -p "$d/secrets/kubernetes.io/serviceaccount"; echo none >"$d/secrets/kubernetes.io/serviceaccount/token"
  openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=test -keyout /dev/null -out "$d/secrets/kubernetes.io/serviceaccount/ca.crt" 2>/dev/null
  chmod -R a+rX "$d"
  # shellcheck disable=SC2046 # the command is one argument a word
  "$RUNTIME" create --name "$n-$1" --user "$(yq "$pod.securityContext.runAsUser" "$M"):$(yq "$pod.securityContext.runAsGroup" "$M")" \
    --cap-drop ALL -e BAO_ADDR=http://127.0.0.1:8200 -e BAO_TOKEN=local-only --entrypoint bao \
    "$(yq "$pod.containers[0].image" "$M")" $(yq "$pod.containers[0].command | .[1:] | join(\" \")" "$M") >/dev/null
  "$RUNTIME" cp "$d/openbao" "$n-$1:/etc/openbao"; "$RUNTIME" cp "$d/unlock" "$n-$1:/openbao/unlock"
  "$RUNTIME" cp "$d/secrets" "$n-$1:/run/secrets"
  "$RUNTIME" start "$n-$1" >/dev/null; ready "$1"
}
bao() { "$RUNTIME" exec -i "$n-$1" bao "${@:2}"; }
# The way openbao-restore.sh does it: never -force, which would leave a server with another key locked for good.
restore() { chmod 644 "$2"; "$RUNTIME" cp "$2" "$n-$1:/tmp/in.snap"; bao "$1" operator raft snapshot restore /tmp/in.snap 2>&1 && ready "$1"; }
ready() { for _ in $(seq 30); do ! bao "$1" token lookup >/dev/null 2>&1 || return 0; sleep 1; done; "$RUNTIME" logs "$n-$1" 2>&1 | tail -5; return 1; }

@test "openbao: unlocks itself, and keeps its values and sign-ins when it restarts" {
  key; server 1 "$SECRET"
  bao 1 kv put secret/t/db PASSWORD=first >/dev/null; bao 1 auth enable -path=cluster jwt >/dev/null
  "$RUNTIME" restart "$n-1" >/dev/null; ready 1
  [ "$(bao 1 kv get -field=PASSWORD secret/t/db)" = first ]
  bao 1 auth list | grep -q "^cluster/"
  run bash -c "'$RUNTIME' logs '$n-1' 2>&1 | grep -E 'first|local-only'"; [ "$status" -eq 1 ]
}

@test "openbao: a backup holds no readable value, and comes back on this server and on a new one with the same key" {
  key; server 1 "$SECRET"; snap="$BATS_TEST_TMPDIR/one.snap"
  bao 1 kv put secret/t/db PASSWORD=first >/dev/null
  # With the backup's own rule, which must not read a value or restore.
  token="$(bao 1 token create -policy=backup -field=token)"
  limited() { "$RUNTIME" exec -e BAO_TOKEN="$token" "$n-1" bao "$@"; }
  limited operator raft snapshot save /tmp/one.snap; "$RUNTIME" cp "$n-1:/tmp/one.snap" "$snap"
  run grep -qa first "$snap"; [ "$status" -eq 1 ]
  run limited kv get secret/t/db; grep -q 403 <<<"$output"
  run limited operator raft snapshot restore /tmp/one.snap; grep -q "permission denied" <<<"$output"
  bao 1 kv put secret/t/db PASSWORD=second >/dev/null
  restore 1 "$snap"; [ "$(bao 1 kv get -field=PASSWORD secret/t/db)" = first ]
  server 2 "$SECRET"; restore 2 "$snap"; [ "$(bao 2 kv get -field=PASSWORD secret/t/db)" = first ]
}

@test "openbao: a backup made with another key, or a damaged one, is refused and changes nothing" {
  key; server 1 "$SECRET"; bao 1 operator raft snapshot save /tmp/one.snap; "$RUNTIME" cp "$n-1:/tmp/one.snap" "$BATS_TEST_TMPDIR/one.snap"
  head -c 9000 "$BATS_TEST_TMPDIR/one.snap" >"$BATS_TEST_TMPDIR/cut.snap"
  openssl rand -out "$BATS_TEST_TMPDIR/other.key" 32; server 2 "$BATS_TEST_TMPDIR/other.key"
  bao 2 kv put secret/t/db PASSWORD=mine >/dev/null
  run restore 2 "$BATS_TEST_TMPDIR/one.snap"; [ "$status" -ne 0 ]; grep -q "different autoseal key" <<<"$output"
  run restore 2 "$BATS_TEST_TMPDIR/cut.snap"; [ "$status" -ne 0 ]; grep -q "unexpected EOF" <<<"$output"
  [ "$(bao 2 kv get -field=PASSWORD secret/t/db)" = mine ]
}

@test "openbao: restoring lists the backups, and backs up first" {
  # Stands in for the hub: it has the real CronJob, every job completes, and it writes down what it is asked.
  export CRON="$BATS_TEST_TMPDIR/cron.yaml"; yq 'select(.kind == "CronJob")' "$INFRA/local/emulators/openbao/backup.yaml" >"$CRON"
  cat >"$BATS_TEST_TMPDIR/bin/kubectl" <<'SH'
#!/usr/bin/env bash
echo "$*" >>"$SECRET.calls"
case "$*" in
  *"get cronjob"*) cat "$CRON" ;; *"get job"*) echo Complete ;; *"apply -f -"*) cat >>"$SECRET.calls" ;;
  *" logs "*) echo 2026-12-29T10-00-00Z.snap ;;
esac
SH
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"; restores() { run "$INFRA/local/scripts/openbao-restore.sh" "$@"; }
  restores; [ "$status" -eq 0 ]; grep -q 2026-12-29T10-00-00Z.snap <<<"$output"; [ "$(grep -c "snapshot restore" "$SECRET.calls")" = 0 ]
  restores '../x; rm'; [ "$status" -ne 0 ]; [ "$(grep -c "snapshot restore" "$SECRET.calls")" = 0 ]
  restores 2026-12-29T10-00-00Z.snap; [ "$status" -eq 0 ]
  first="$(grep -n "from=cronjob/openbao-backup" "$SECRET.calls" | head -1 | cut -d: -f1)"
  [ "$first" -lt "$(grep -n "snapshot restore" "$SECRET.calls" | head -1 | cut -d: -f1)" ]
}
