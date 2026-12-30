#!/usr/bin/env bats
# The real Dex with the published settings sends people to GitHub, and still knows the made-up ones. GitHub itself isn't asked.
setup() { INFRA="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"; RUNTIME="${KIND_EXPERIMENTAL_PROVIDER:-docker}"; n="sk-dex-$$"; T="$BATS_TEST_TMPDIR"; }
teardown() { "$RUNTIME" rm -f "$n" >/dev/null 2>&1 || true; }

@test "github sign-in: Dex offers GitHub next to the made-up people, and asks it for teams" {
  GITOPS_DIR="$T/gitops" NO_COMMIT=1 GITHUB_CLIENT_ID=Iv1.test PLATFORM_ADMINS=alice "$INFRA/platform/render/publish-platform.sh"
  f="$T/gitops/platform/hub/emulators/dex/dex.yaml"
  yq 'select(.kind == "ConfigMap") | .data."config.yaml"' "$f" >"$T/config.yaml"; chmod 644 "$T/config.yaml"
  "$RUNTIME" create --name "$n" -e GITHUB_CLIENT_SECRET=test-only --entrypoint dex "$(yq 'select(.kind == "Deployment") | .spec.template.spec.containers[0].image' "$f")" serve /config.yaml >/dev/null
  "$RUNTIME" cp "$T/config.yaml" "$n:/config.yaml"; "$RUNTIME" start "$n" >/dev/null
  ask() { "$RUNTIME" exec "$n" wget -S -O- "$1" 2>&1 || true; }
  client='client_id=argocd&redirect_uri=http%3A%2F%2Flocalhost%3A8080%2Fauth%2Fcallback&response_type=code&scope=openid+groups&state=x'
  for _ in $(seq 20); do page="$(ask "http://127.0.0.1:5556/auth?$client")"; [[ "$page" != *"/auth/github"* ]] || break; sleep 1; done
  [[ "$page" == *"/auth/github"* ]] || false; [[ "$page" == *"/auth/local"* ]] || false
  sent="$("$RUNTIME" run --rm --network "container:$n" --entrypoint curl "$(yq 'select(.kind == "Deployment" and .metadata.name == "grafana") | .spec.template.spec.containers[0].image' "$INFRA/platform/telemetry/grafana.yaml")" -s -o /dev/null -w '%{redirect_url}' "http://127.0.0.1:5556/auth/github?$client")"
  echo "$sent"; [[ "$sent" == https://github.com/login/oauth/authorize\?*client_id=Iv1.test* ]] || false; [[ "$sent" == *read%3Aorg* ]] || false
}
