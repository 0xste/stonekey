#!/usr/bin/env bats
# What a tenant's setup may contain (docs/platform/tenant-setups.md): everything we render is accepted, and each change below is refused.
# With the real rules and Kyverno's tester, without a cluster. It only tries new objects: no updates and no deletes.

bats_require_minimum_version 1.5.0

setup_file() { # the example service, on every cluster of every provider, with every network rule there is, owners of its own and a laptop's own signing key
  export INFRA; INFRA="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
  export D="$INFRA/build/setups-test"; rm -rf "$D"; mkdir -p "$D/signing" "$D/crds"
  printf -- '-----BEGIN PUBLIC KEY-----\nexample\n-----END PUBLIC KEY-----\n' >"$D/signing/cosign.pub"
  cp -R "$INFRA/tenant/example-service" "$D/service"
  yq -i '.network = {"allowFrom": ["other-org/web"], "allowTo": {"tenants": ["other-org/db"], "ranges": [{"cidr": "203.0.113.0/24", "port": 5432}], "hosts": ["api.example.com"]}}' "$D/service/.stonekey/example-api/values.yaml"
  echo '/.stonekey/example-api/ @another-owner @example-org/another-team' >>"$D/service/CODEOWNERS"
  REPOSITORY=example-org/example-service GITOPS_MODE=monorepo GITOPS_DIR="$D/gitops" "$INFRA/platform/render/stonekey-render.sh" "$D/service/.stonekey/example-api" >/dev/null
  # Each cluster's in a tenant of its own, with a name just as long, as the tester refuses two objects with the same name.
  i=10; for dir in "$D"/gitops/clusters/_hub/*/tenants/* "$D"/gitops/clusters/*/*/*/*/_cluster/tenants/*; do
    i=$((i + 1)); side=workload; [[ "$dir" != */_hub/* ]] || side=hub
    find "$dir" -name '*.yaml' -exec yq . {} \; -exec echo --- \; | sed "s/example-org--example-service/example-org--rendered-it-$i/g" >>"$D/$side.yaml"
  done
  yq -i 'select(.kind)' "$D/hub.yaml"; yq -i 'select(.kind)' "$D/workload.yaml"
  # The platform's own objects that the rules compare with, as they are on a hub and on a cluster.
  NO_COMMIT=1 GITOPS_DIR="$D/published" "$INFRA/platform/render/publish-platform.sh" >/dev/null
  # Each hub has a git address of its own, and here they are tried together.
  GIT="$(yq '[.clusters[].git | select(.)] | unique | .[]' "$INFRA/platform/inventory/clusters.yaml")" yq 'select(.kind == "AppProject" and .metadata.name == "tenant-setups") | .spec.sourceRepos = (strenv(GIT) | split("\n"))' \
    "$D/published/platform/hub/root-apps.yaml" >"$D/hub-with.yaml"
  cp "$D/published/platform/workload/policies/image-build.yaml" "$D/workload-with.yaml"
  # Only to tell the tester that these kinds exist.
  yq -N 'select(.apiVersion | test("[.].*/")) | .apiVersion + " " + .kind' "$D"/{hub,workload}.yaml | grep -v '[.]k8s[.]io/' | sort -u | while IFS='/ ' read -r group version kind; do
    plural="$(tr '[:upper:]' '[:lower:]' <<<"$kind" | sed 's/y$/ie/')s"
    G="$group" V="$version" K="$kind" P="$plural" yq -n '{"apiVersion": "apiextensions.k8s.io/v1", "kind": "CustomResourceDefinition", "metadata": {"name": strenv(P) + "." + strenv(G)},
      "spec": {"group": strenv(G), "scope": "Namespaced", "names": {"kind": strenv(K), "plural": strenv(P)},
      "versions": [{"name": strenv(V), "served": true, "storage": true, "schema": {"openAPIV3Schema": {"type": "object", "x-kubernetes-preserve-unknown-fields": true}}}]}}' >"$D/crds/$plural.$group.yaml"
  done
  cat >"$D/user.yaml" <<'Y'
apiVersion: cli.kyverno.io/v1alpha1
kind: UserInfo
metadata:
  name: setups
userInfo:
  username: system:serviceaccount:argocd:tenant-setups
Y
}

try() { # try <hub or workload> <objects> <pass or fail> [user]: prints a row for each rule that has a say about an object
  t="$D/test-$BATS_TEST_NUMBER"; mkdir "$t"; cp "$D"/crds/*.yaml "$t"; cp "${4:-$D/user.yaml}" "$t/user.yaml"; cp "$2" "$t/objects.yaml"
  policy="$INFRA/platform/$1/policies/tenant-setups.yaml"
  # The tester finds what a rule compares with only if the kind has no namespace and an easy plural. So it gets the same object as another kind.
  yq '(select(.spec.paramKind) | .spec.paramKind) = {"apiVersion": "stonekey.xyz/v1", "kind": "Compared"} | del(.spec.paramRef.namespace)' "$policy" >"$t/rules.yaml"
  # The tester wants every namespace there is, once, and for each rule the objects it is about.
  namespaces="$(comm -13 <(yq -N 'select(.kind == "Namespace") | .metadata.name' "$t/objects.yaml" | sort -u) <(yq -N '.metadata.namespace | select(.)' "$t/objects.yaml" | sort -u))"
  { printf 'apiVersion: cli.kyverno.io/v1alpha1\nkind: ClusterResource\nmetadata: { name: all }\nspec:\n  crds:\n'; (cd "$D/crds" || exit; printf '    - %s\n' *.yaml)
    echo '  resources:'; while read -r n; do [ -z "$n" ] || echo "    - { apiVersion: v1, kind: Namespace, metadata: { name: $n } }"; done <<<"$namespaces"
    echo "    - $(yq -o json -I0 '.apiVersion = "stonekey.xyz/v1" | .kind = "Compared" | del(.metadata.namespace)' "$D/$1-with.yaml")"; } >"$t/all.yaml"
  { printf 'apiVersion: cli.kyverno.io/v1alpha1\nkind: Test\nmetadata: { name: setups }\npolicies: [rules.yaml]\nresources: [objects.yaml]\nuserinfo: user.yaml\nclusterResources: [all.yaml]\nresults:\n'
    yq -N '(.apiVersion | select(contains("/")) // "" | sub("/.*", "")) + "/" + (.kind | downcase | sub("y$", "ie")) + "s " + .kind + " " + .apiVersion + " " + .metadata.name + " " + (.metadata.namespace // "")' "$t/objects.yaml" | while read -r resource kind version name namespace; do
      R="$resource" yq -N 'select(.kind == "ValidatingAdmissionPolicy") | select(.spec.matchConstraints.resourceRules[] | (.apiGroups[0] + "/") as $g | .resources[] | select($g + . == strenv(R))) | .metadata.name' "$policy" | while read -r rule; do
        echo "  - { policy: $rule, isValidatingAdmissionPolicy: true, kind: $version/$kind, resources: [${namespace:+$namespace/}$name], result: $3 }"
      done; done | sort -u; } >"$t/kyverno-test.yaml"
  kyverno test "$t" --detailed-results --remove-color 2>"$t/errors" || { cat "$t/errors"; return 1; }
}

accepted() { # accepted <hub or workload>: each object we render, by every rule about it
  [ "$(yq -N .kind "$D/$1.yaml" | grep -c .)" -gt 20 ]
  out="$(try "$1" "$D/$1.yaml" pass || true)"; echo "$out"; grep -q ' 0 tests failed' <<<"$out"
  # It also passes what a rule didn't look at, so each pair of a rule and an object has to be there as looked at.
  want="$(yq -e '.results[] | .policy + " " + .kind + "/" + .resources[0]' "$D/test-$BATS_TEST_NUMBER/kyverno-test.yaml" | sort -u)"; [ -n "$want" ]
  none="$(comm -23 <(echo "$want") <(grep '│ Ok ' <<<"$out" | sed 's/^│[^│]*│ \([^ ]*\) *│[^│]*│ \([^ ]*\) .*/\1 \2/' | sort -u))"
  [ -z "$none" ] || { echo "not looked at:"; echo "$none"; return 1; }
}

refused() { # refused <hub or workload>, and on stdin: <kind> [name] ~ <change> ~ <part of the message>
  local i=10 object change why kind name bad=0; : >"$D/$1-bad.yaml"; : >"$D/$1-want"
  while IFS='~' read -r object change why; do
    read -r kind name <<<"$object"; i=$((i + 1)); why="$(sed 's/^ *//; s/ *$//' <<<"$why")"
    # Each change in a tenant of its own, so its result can be told from the others.
    K="$kind" N="${name:-}" yq ea "[select(.kind == strenv(K) and (strenv(N) == \"\" or .metadata.name == strenv(N)))] | .[0] | select(.) | $change" "$D/$1.yaml" \
      | sed "s/example-org--rendered-it-../example-org--changed-case-$i/g" >"$D/one.yaml"
    [ -s "$D/one.yaml" ] || { echo "nothing to change: $object ~ $change"; return 1; }
    { echo ---; cat "$D/one.yaml"; } >>"$D/$1-bad.yaml"
    echo "$(yq '[.apiVersion, .kind, .metadata.namespace // "", .metadata.name] | join("/") | sub("//", "/")' "$D/one.yaml")~$why~$change" >>"$D/$1-want"
  done
  out="$(try "$1" "$D/$1-bad.yaml" fail || true)"
  while IFS='~' read -r object why change; do
    grep -F "│ $object " <<<"$out" | grep '│ Ok ' | grep -qF -- "$why" || { echo "not refused: $object, $change (want: $why)"; bad=1; }
  done <"$D/$1-want"
  [ "$bad" = 0 ] || { echo "$out"; return 1; }
}

@test "setups: the project, the rights and the rules know the same kinds" {
  p="$INFRA/platform"
  [ "$(yq -N 'select(.kind == "ApplicationSet" and (.metadata.name | test("^(hub-)?tenants$"))) | .spec.template.spec.project' "$p/bootstrap/root-apps.yaml" | xargs)" = "tenant-setups tenant-setups" ]
  rights() { yq -N 'select(.kind == "ClusterRole") | .rules[] | select(.verbs | contains(["create"])) | .apiGroups[0] as $g | .resources[] | $g + " " + .' "$p/$1/tenant-setups.yaml" | sort; }
  ruled() { yq -N 'select(.kind == "ValidatingAdmissionPolicy" and .metadata.name == "tenant-setups-place") | .spec.matchConstraints.resourceRules[] | select(.operations | contains(["CREATE", "UPDATE", "DELETE"])) | .apiGroups[0] as $g | .resources[] | $g + " " + .' "$p/$1/policies/tenant-setups.yaml" | sort; }
  for side in hub workload; do [ -n "$(rights $side)" ]; [ "$(rights $side)" = "$(ruled $side)" ]; done
  allowed="$(yq '.spec | (.clusterResourceWhitelist + .namespaceResourceWhitelist)[] | .group + " " + (.kind | downcase | sub("y$", "ie")) + "s"' "$D/hub-with.yaml" | sort)"
  [ "$allowed" = "$({ rights hub; rights workload; } | sort -u)" ]
  rendered="$(yq -N '(.apiVersion | select(contains("/")) // "" | sub("/.*", "")) + " " + (.kind | downcase | sub("y$", "ie")) + "s"' "$D/hub.yaml" "$D/workload.yaml" | sort -u)"
  [ "$allowed" = "$rendered" ]
}

@test "setups: the hub accepts everything we render" { accepted hub; }
@test "setups: a cluster accepts everything we render" { accepted workload; }

@test "setups: nobody else is held to these rules" {
  sed 's/argocd:tenant-setups/argocd:argocd-application-controller/' "$D/user.yaml" >"$D/other.yaml"
  yq ea '[select(.kind == "RoleBinding")] | .[0] | .metadata.namespace = "kube-system"' "$D/hub.yaml" >"$D/one.yaml"
  out="$(try hub "$D/one.yaml" fail "$D/other.yaml" || true)"; echo "$out"
  [[ "$out" == *"RoleBinding/kube-system/deployer "*"got skip"* && "$out" == *" 0 tests passed"* ]] || false
}

@test "setups: the hub refuses a setup outside the tenant's namespace" {
  refused hub <<'X'
Namespace ~ .metadata.name = "kube-system" ~ stays in the tenant's own namespace
Namespace ~ .metadata.labels."stonekey.xyz/tenant" = "other--tenant" ~ carries its own name
Namespace ~ .metadata.labels."pod-security.kubernetes.io/enforce" = "privileged" ~ restricted Pod Security level
Namespace ~ .metadata.labels."pod-security.kubernetes.io/enforce-version" = "v1.0" ~ restricted Pod Security level
Namespace ~ del(.metadata.labels) ~ carries its own name
Namespace ~ .metadata.annotations."stonekey.xyz/viewers" = "someone, *" ~ lists who may look by name
AppProject ~ .metadata.name = "platform" ~ stays in the tenant's own namespace
AppProject ~ .metadata.namespace = "crossplane-system" ~ stays in the tenant's own namespace
Role deployer ~ .metadata.namespace = "crossplane-system" ~ stays in the tenant's own namespace
RoleBinding ~ .metadata.namespace = "argocd" ~ stays in the tenant's own namespace
Policy ~ .metadata.namespace = "clusters" ~ stays in the tenant's own namespace
AuthBackendRole ~ .metadata.namespace = "clusters" ~ stays in the tenant's own namespace
PodIdentityAssociation ~ .metadata.namespace = "clusters" ~ stays in the tenant's own namespace
X
}

@test "setups: a cluster refuses a setup outside the tenant's namespace" {
  refused workload <<'X'
Namespace ~ .metadata.name = "kube-system" ~ stays in the tenant's own namespace
Namespace ~ .metadata.labels."stonekey.xyz/tenant" = "other--tenant" ~ carries its own name
Namespace ~ .metadata.labels."pod-security.kubernetes.io/enforce" = "baseline" ~ restricted Pod Security level
Namespace ~ del(.metadata.labels."stonekey.xyz/unsigned-images") ~ they stay refused
ResourceQuota ~ .metadata.name = "another" ~ covers all its pods
ResourceQuota ~ del(.spec.hard.pods) ~ covers all its pods
ResourceQuota ~ .metadata.namespace = "kube-system" ~ stays in the tenant's own namespace
LimitRange ~ .metadata.namespace = "kube-system" ~ stays in the tenant's own namespace
NetworkPolicy tenant ~ .metadata.namespace = "kube-system" ~ stays in the tenant's own namespace
CiliumNetworkPolicy ~ .metadata.namespace = "kube-system" ~ stays in the tenant's own namespace
Role ~ .metadata.namespace = "kube-system" ~ stays in the tenant's own namespace
RoleBinding ~ .metadata.namespace = "kube-system" ~ stays in the tenant's own namespace
NamespacedImageValidatingPolicy ~ .metadata.namespace = "kyverno" ~ stays in the tenant's own namespace
X
}

@test "setups: no rule names a variable by a word that Kubernetes keeps for itself, which the tester lets pass" {
  run -1 grep -rnE 'name: (as|break|const|continue|else|false|for|function|if|import|in|let|loop|null|namespace|package|return|true|var|void|while)(,|$)' \
    "$INFRA/platform/hub/policies" "$INFRA/platform/workload/policies"
}
