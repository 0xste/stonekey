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
  "$RUNTIME" create --name "$n-$1" --user "$(yq "$pod.securityContext.runAsUser" "$M"):$(yq "$pod.securityContext.runAsGroup" "$M")" \
    --cap-drop ALL -e BAO_ADDR=http://127.0.0.1:8200 -e BAO_TOKEN=local-only --entrypoint bao \
    "$(yq "$pod.containers[0].image" "$M")" $(yq "$pod.containers[0].command | .[1:] | join(\" \")" "$M") >/dev/null
  "$RUNTIME" cp "$d/openbao" "$n-$1:/etc/openbao"; "$RUNTIME" cp "$d/unlock" "$n-$1:/openbao/unlock"
  "$RUNTIME" cp "$d/secrets" "$n-$1:/run/secrets"
  "$RUNTIME" start "$n-$1" >/dev/null; ready "$1"
}
bao() { "$RUNTIME" exec -i "$n-$1" bao "${@:2}"; }
ready() { for _ in $(seq 30); do ! bao "$1" token lookup >/dev/null 2>&1 || return 0; sleep 1; done; "$RUNTIME" logs "$n-$1" 2>&1 | tail -5; return 1; }

@test "openbao: unlocks itself, and keeps its values and sign-ins when it restarts" {
  key; server 1 "$SECRET"
  bao 1 kv put secret/t/db PASSWORD=first >/dev/null; bao 1 auth enable -path=cluster jwt >/dev/null
  "$RUNTIME" restart "$n-1" >/dev/null; ready 1
  [ "$(bao 1 kv get -field=PASSWORD secret/t/db)" = first ]
  bao 1 auth list | grep -q "^cluster/"
  ! "$RUNTIME" logs "$n-1" 2>&1 | grep -E "first|local-only"
}
