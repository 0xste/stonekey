#!/usr/bin/env bash
# End-to-end check for one local workload cluster, managed from the hub:
#   hub      1. this cluster's Argo CD Applications (on the hub) are Synced/Healthy
#            2. every Bucket XR from this cluster's claims Applications is Ready
#            3. its physical bucket exists in the cluster's storage (real AWS CLI, from inside the hub):
#               storage s3 -> AWS Emulator, s3-compatible -> the S3-compatible server (with its key)
#   workload 4. every Deployment in a tenant namespace is rolled out, on tenant nodes only
#            5. the <name>-bucket ConfigMap was delivered into the workload cluster (STORAGE_PROVIDER
#               = the cluster's storage) and the pod sees BUCKET_NAME
#            6. GitOps: self-heal of drift, and a bot commit applied / its revert pruned
#            7. the audit trail has what was done by hand, on this cluster and on the hub
#            8. Crossplane added no package by itself, which would be the newest and not the pinned version
#            9. nothing on the hub is written all the time, as a repair that never works would be
#           10. whoever breaks into Grafana reaches the stores and Dex, and nothing else on the hub or outside
#           11. nobody deletes a definition by accident, and every bucket or cluster with it
#           12. the gateway drops headers a stranger forged, and those that say what a service runs on
#           13. and refuses too much from one caller, without cutting off the others or the health check
#           14. a disk can be had, and the Postgres operator runs only for a database, in its namespace alone
#
#   e2e.sh <workload-context> <hub-context>
set -euo pipefail
ctx="${1:?usage: e2e.sh <workload-context> <hub-context>}"
hub="${2:?usage: e2e.sh <workload-context> <hub-context>}"
cluster="${ctx#kind-}"
k() { kubectl --context "$ctx" "$@"; }   # workload cluster
h() { kubectl --context "$hub" "$@"; }   # hub
AWSCLI_IMAGE="docker.io/amazon/aws-cli:2.43.7"
. "$(dirname "$0")/restricted.sh"
fail=0
ok()  { echo "  ok    $*"; }
bad() { echo "  FAIL  $*"; fail=1; }
# Writes to the hub since it started, by kind. Something that never settles writes the same object again and again.
writes() { h get --raw /metrics | sed -nE 's/^apiserver_request_total\{.*group="([^"]*)".*,resource="([^"]+)".*verb="(PUT|PATCH)".*\} (.*)$/\2.\1 \4/p' |
  awk '$1 !~ /^(leases|events)\./ { n[$1] += $2 } END { for (k in n) printf "%s %d\n", k, n[k] }' | sort; }
busy() { join <(echo "$writes0") <(writes) | awk -v s="$(( $(date +%s) - since ))" '($3 - $2) / s > 5 { printf "%s (%d a second) ", $1, ($3 - $2) / s }'; }
apps() { h -n argocd get applications -l "stonekey.xyz/cluster=$cluster${1:+,$1}" -o name; }

since=$(date +%s); writes0="$(writes)"; [ -n "$writes0" ] || bad "the hub doesn't say how much is written"

# Argo CD creates a service's applications a little after the commit. Without them there is nothing to test.
infra="$(cd "$(dirname "$0")/../.." && pwd)"
for component in service claims; do
  t0=$(date +%s)
  until [ -n "$(apps "stonekey.xyz/component=$component")" ]; do
    [ $(( $(date +%s) - t0 )) -lt "${E2E_WAIT:-300}" ] ||
      { echo "FAILED: no $component application on $cluster; run 'make render' in tenant/example-service first"; exit 1; }
    make --no-print-directory -C "$infra" sync; sleep 10
  done
done
make --no-print-directory -C "$infra" wait CLUSTER="$cluster"

echo "== hub: Argo CD applications for $cluster"
all="$(h -n argocd get applications -l "stonekey.xyz/cluster=$cluster" \
  -o jsonpath='{range .items[*]}{.metadata.name}={.status.sync.status}/{.status.health.status}{"\n"}{end}')"
[ -n "$all" ] || bad "no Applications on the hub for $cluster (registered? make up CLUSTER=$cluster)"
for a in $all; do
  case "$a" in *=Synced/Healthy) ok "${a%%=*}" ;; *) bad "$a" ;; esac
done

# The cluster's identity on the hub (publish-platform.sh): storage, its endpoint and real region.
envcfg() { h get environmentconfigs.apiextensions.crossplane.io "$cluster" -o jsonpath="{.data.$1}" 2>/dev/null || true; }
storage="$(envcfg storage)"; env="$(envcfg env)"; endpoint="$(envcfg storageEndpoint)"; preg="$(envcfg providerRegion)"
case "$storage" in
  s3)            s3ns=aws-emulator;  s3what="AWS Emulator"
                 s3key=e2e; s3secret=e2e ;;   # the emulator runs with --auth off
  s3-compatible) s3ns=s3-compatible; s3what="the S3-compatible server"
                 . "$(dirname "$0")/../storage/garage.env"; s3key="$GARAGE_DEFAULT_ACCESS_KEY"; s3secret="$GARAGE_DEFAULT_SECRET_KEY" ;;
  *)             bad "EnvironmentConfig $cluster: storage '$storage' can't be checked locally (want s3 or s3-compatible)"; s3ns="" ;;
esac
[ -z "$storage" ] || [ -n "$endpoint" ] || bad "EnvironmentConfig $cluster has no storageEndpoint"

echo "== hub: buckets ($storage${endpoint:+ at $endpoint})"
buckets=""
for app in $(apps stonekey.xyz/component=claims); do
  buckets+="$(h -n argocd get "$app" -o jsonpath='{range .status.resources[?(@.kind=="Bucket")]}{.namespace}/{.name}{"\n"}{end}')"$'\n'
done
buckets="$(echo "$buckets" | sed '/^$/d' | sort -u)"
[ -n "$buckets" ] || bad "no buckets"
for b in $buckets; do
  ns="${b%/*}" name="${b#*/}"
  if ! h -n "$ns" wait "buckets.platform.stonekey.xyz/$name" --for=condition=Ready --timeout=5m >/dev/null; then
    bad "$b not Ready: $(h -n "$ns" get "buckets.platform.stonekey.xyz/$name" -o jsonpath='{.status.conditions[?(@.type=="Ready")].message}')"
    continue
  fi
  physical="$(h -n "$ns" get "buckets.platform.stonekey.xyz/$name" -o jsonpath='{.status.bucketName}')"
  [ -n "$s3ns" ] && [ -n "$endpoint" ] || continue
  # Signed for the bucket's real region: the S3-compatible server rejects any other.
  pod="e2e-head-bucket-$RANDOM"
  if h -n "$s3ns" run "$pod" --rm -i --quiet --restart=Never --image="$AWSCLI_IMAGE" --override-type=strategic --overrides="$(restricted "$pod")" \
       --env AWS_ACCESS_KEY_ID="$s3key" --env AWS_SECRET_ACCESS_KEY="$s3secret" --env AWS_DEFAULT_REGION="${preg:-us-east-1}" \
       -- s3api head-bucket --bucket "$physical" --endpoint-url "$endpoint" >/dev/null 2>&1; then
    ok "$b -> s3://$physical exists in $s3what"
  else
    bad "$b -> s3://$physical not found in $s3what"
  fi
  # Garage has none of these settings.
  if [ "$storage" = s3 ]; then
    # Its log, not `run -i`: attaching late loses the first lines.
    pod="e2e-safety-$RANDOM"
    h -n "$s3ns" run "$pod" --restart=Never --image="$AWSCLI_IMAGE" --override-type=strategic --overrides="$(restricted "$pod")" \
      --env AWS_ACCESS_KEY_ID="$s3key" --env AWS_SECRET_ACCESS_KEY="$s3secret" --env AWS_DEFAULT_REGION="${preg:-us-east-1}" \
      --env B="$physical" --env AWS_ENDPOINT_URL="$endpoint" --command -- sh -c '
        aws s3api get-public-access-block --bucket "$B" --query "PublicAccessBlockConfiguration.*" --output text
        aws s3api get-bucket-encryption --bucket "$B" --query "ServerSideEncryptionConfiguration.Rules[].ApplyServerSideEncryptionByDefault.SSEAlgorithm" --output text
        aws s3api get-bucket-versioning --bucket "$B" --query Status --output text' >/dev/null
    h -n "$s3ns" wait pod "$pod" --for=jsonpath='{.status.phase}'=Succeeded --timeout=60s >/dev/null || true
    got="$(h -n "$s3ns" logs "$pod" | tr -s '\t\n' '  ')"; h -n "$s3ns" delete pod "$pod" --wait=false >/dev/null
    want="True True True True AES256 $([ "$env" = production ] && echo Enabled || echo None) "
    if [ "$got" = "$want" ]; then ok "$b is encrypted and never public"; else bad "$b safety settings: got '$got', want '$want'"; fi
  fi
done

echo "== hub: Cluster API"
for part in coreprovider/cluster-api/capi-system bootstrapprovider/kubeadm/capi-kubeadm-bootstrap-system controlplaneprovider/kubeadm/capi-kubeadm-control-plane-system; do
  IFS=/ read -r kind name in <<<"$part"
  if h -n "$in" wait "${kind}s.operator.cluster.x-k8s.io/$name" --for=condition=Ready --timeout=5m >/dev/null; then ok "$kind $name"; else bad "$kind $name isn't ready"; fi
done

echo "== hub: OpenBao keeps its values, and is backed up"
bao() { h -n openbao exec deploy/openbao -- bao "$@"; }
value="$RANDOM$RANDOM"; bao kv put secret/_hub/e2e VALUE="$value" >/dev/null
h -n openbao delete pod -l app.kubernetes.io/name=openbao --wait >/dev/null; h -n openbao rollout status deploy/openbao --timeout=120s >/dev/null
if [ "$(bao kv get -field=VALUE secret/_hub/e2e)" = "$value" ]; then ok "a restart loses nothing"; else bad "a restart lost its values"; fi
backup="e2e-backup-$RANDOM"; h -n openbao create job "$backup" --from=cronjob/openbao-backup >/dev/null
if h -n openbao wait job "$backup" --for=condition=Complete --timeout=120s >/dev/null; then ok "a backup reaches the bucket"
else bad "no backup: $(h -n openbao logs "job/$backup" --all-containers --tail=5 2>&1)"; fi
h -n openbao delete job "$backup" --wait=false >/dev/null
restore="$infra/local/scripts/openbao-restore.sh"; newest="$("$restore" 2>/dev/null | awk '{ print $NF }' | sort | tail -1)"
bao kv put secret/_hub/e2e VALUE=changed >/dev/null
if got="$("$restore" "$newest" 2>&1)" && [ "$(bao kv get -field=VALUE secret/_hub/e2e)" = "$value" ]; then ok "restoring it brings the old value back"
else bad "not restored: $got"; fi
bao kv metadata delete secret/_hub/e2e >/dev/null

echo "== hub: definitions are kept"
# Deleting one deletes every object of its kind. Dry runs, which are refused like the real thing.
open=""
for d in customresourcedefinition/storedbuckets.platform.stonekey.xyz customresourcedefinition/clusters.cluster.x-k8s.io \
  customresourcedefinition/applications.argoproj.io compositeresourcedefinition/storedbuckets.platform.stonekey.xyz \
  provider.pkg.crossplane.io/provider-aws-s3 namespace/stonekey-buckets namespace/stonekey-postgres namespace/clusters; do
  said="$(h delete "$d" --dry-run=server 2>&1 || true)"
  grep -q stonekey.xyz/allow-delete <<<"$said" || open+="$d "
done
if [ -z "$open" ]; then ok "refuses to delete a definition, or the namespace of the buckets or clusters"; else bad "can be deleted, and everything of its kind with it: $open"; fi

echo "== hub: pods without root's rights"
# Exceptions: Kubernetes' own, KIND's storage, and what has to read the node (architecture.bats).
open="$(h get ns -o json | yq -p json '.items[] | .metadata.name + " " + (.metadata.labels["pod-security.kubernetes.io/enforce"] // "none")' |
  grep -v ' restricted$' | grep -vxE '(kube-system|local-path-storage) none|(audit|capd-system|stonekey-system) privileged' | xargs || true)"
if [ -z "$open" ]; then ok "every namespace asks for the restricted level"; else bad "no restricted level: $open"; fi
# The label only stops new pods, so also what runs already.
said="$(h label ns --all --overwrite --dry-run=server pod-security.kubernetes.io/enforce=restricted 2>&1 | grep 'existing pods' | grep -oE 'namespace "[^"]*"' | grep -vE '"(kube-system|local-path-storage|audit|capd-system|stonekey-system)"' | xargs || true)"
if [ -z "$said" ]; then ok "and every pod in them meets it"; else bad "a pod doesn't meet it: $said"; fi

echo "== hub: what Crossplane may do"
# As Crossplane, with dry runs: each of these is a way to the whole hub, or to a tenant's files.
xp() { h --as=system:serviceaccount:crossplane-system:crossplane "$@"; }
open=""
for ask in "impersonate serviceaccounts -n argocd" "create deployments.apps -n openbao" "patch secrets -n openbao" \
  "create serviceaccounts --subresource=token -n argocd" "create mutatingwebhookconfigurations" "patch validatingwebhookconfigurations/cert-manager-webhook" \
  "delete buckets.s3.aws.m.upbound.io -n stonekey-buckets" "deletecollection buckets.s3.aws.m.upbound.io -n stonekey-buckets"; do
  # shellcheck disable=SC2086 # one word each
  [ "$(xp auth can-i $ask 2>/dev/null)" = no ] || open+="$ask; "
done
for d in applications.argoproj.io clusters.cluster.x-k8s.io; do
  said="$(xp annotate --overwrite crd "$d" stonekey.xyz/e2e=1 --dry-run=server 2>&1 || true)"
  grep -q "Crossplane may only change its own" <<<"$said" || open+="change $d; "
done
xp annotate --overwrite crd storedbuckets.platform.stonekey.xyz stonekey.xyz/e2e=1 --dry-run=server >/dev/null 2>&1 || open+="(and it can't change its own); "
# Of Argo CD's Secrets, only those of other clusters: no program in them, not the hub itself, and no token of Argo CD's own.
login() { # <name> <type> <server> <config>
  N="$1" T="$2" SERVER="$3" CONFIG="$4" yq -n '.apiVersion = "v1" | .kind = "Secret" | .type = strenv(T) | .metadata.name = strenv(N)
    | .metadata.labels."argocd.argoproj.io/secret-type" = "cluster" | .metadata.annotations."kubernetes.io/service-account.name" = "argocd-server"
    | .stringData.name = "e2e" | .stringData.server = strenv(SERVER) | .stringData.config = strenv(CONFIG)' | xp -n argocd create --dry-run=server -f - 2>&1 || true; }
plain='{"tlsClientConfig":{"caData":"Y2E="},"bearerToken":"a.b-c_d"}' there=https://e2e:7443
refused() { grep -q "ValidatingAdmissionPolicy 'crossplane-cluster-secrets'" <<<"$2" || open+="$1; "; }
grep -q created <<<"$(login cluster-e2e Opaque $there "$plain")" || open+="(and it can't register a cluster); "
refused "name a program for Argo CD" "$(login cluster-e2e Opaque $there '{"tlsClientConfig":{"caData":"Y2E="},"execProviderConfig":{"command":"sh"}}')"
refused "give Argo CD another login to the hub" "$(login cluster-e2e Opaque https://kubernetes.default.svc "$plain")"
refused "make another Secret in argocd" "$(login e2e Opaque $there "$plain")"
refused "get a token of Argo CD's" "$(login cluster-e2e kubernetes.io/service-account-token $there "$plain")"
refused "change Argo CD's own Secret" "$(xp -n argocd annotate secret argocd-secret stonekey.xyz/e2e=1 --dry-run=server 2>&1 || true)"
if [ -z "$open" ]; then ok "Crossplane can't act as others, or change what isn't its own"; else bad "Crossplane may: $open"; fi

if [ -n "$(h get registeredcluster "$cluster" --ignore-not-found -o name)" ]; then
  echo "== hub: the registration of $cluster"
  if h wait registeredcluster "$cluster" --for=condition=Ready --timeout=60s >/dev/null; then ok "the hub registered it"; else bad "the registration isn't ready"; fi
  there() { k auth can-i "$@" --as=system:serviceaccount:crossplane-system:crossplane 2>/dev/null; }
  if [ "$(there create configmaps -A)" = yes ] && [ "$(there get secrets -A)$(there create pods -A)$(there create clusterrolebindings)" = nonono ]; then ok "on it, Crossplane may make what claims need, and nothing else"
  else bad "on it, Crossplane may do something else than what claims need"; fi
fi

echo "== hub: who Argo CD's page may act as"
page() { h auth can-i impersonate serviceaccounts "$@" --as=system:serviceaccount:argocd:argocd-server 2>/dev/null; }
if [ "$(page -n tenant-deployers)" = yes ] && [ "$(page -A)$(page -n argocd)$(page -n crossplane-system)" = nonono ]; then ok "a tenant's deployer, and nobody else"
else bad "Argo CD's page may act as others"; fi

echo "== hub: network rules"
# <namespace> <label: value>: what a pod there can connect to. It is never ready, so no Service sends anybody to it.
reaches() {
  local pod="e2e-network-$RANDOM" list="internet 1.1.1.1 443" name ns svc port ip
  while read -r name ns svc port; do
    ip="$(h -n "$ns" get svc "$svc" --ignore-not-found -o jsonpath='{.spec.clusterIP}' 2>/dev/null)"
    [ -z "$ip" ] || list="$list,$name $ip $port"
  done <<LIST
loki telemetry loki 3100
mimir telemetry mimir 8080
tempo telemetry tempo 3200
dex dex dex 5556
openbao openbao openbao 8200
argocd argocd argocd-server 80
crossplane crossplane-system crossplane-webhooks 9443
cluster-api capi-system capi-webhook-service 443
control-plane default kubernetes 443
git-server stonekey-system git-server 80
LIST
  h apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: { name: $pod, namespace: $1, labels: { $2 } }
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext: { runAsNonRoot: true, runAsUser: 1000, seccompProfile: { type: RuntimeDefault } }
  containers:
    - name: ask
      image: $(h -n stonekey-system get deploy git-server -o jsonpath='{.spec.template.spec.containers[0].image}')
      # The rules take a moment to count for a new pod.
      command: [sh, -c, 'sleep 5; echo "\$LIST" | tr , "\n" | { while read -r name ip port; do { ! nc -z -w 3 "\$ip" "\$port" 2>/dev/null || echo "\$name"; } & done; wait; } | sort; echo asked']
      env: [{ name: LIST, value: "$list" }]
      readinessProbe: { exec: { command: ["false"] } }
      resources: { limits: { memory: 32Mi } }
      securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: [ALL] } }
YAML
  h -n "$1" wait pod "$pod" --for=jsonpath='{.status.phase}'=Succeeded --timeout=120s >/dev/null || true
  h -n "$1" logs "$pod" | xargs || true
  h -n "$1" delete pod "$pod" >/dev/null   # and wait: while it is there, "exec deploy/grafana" could pick it
}
# <who> <namespace> <label: value> <what it may reach>. "asked" says the pod got to the end, so that silence isn't taken for a closed door.
# "internet?" is for those that may reach it, as it isn't there on every machine.
only() {
  local got want="$4"; got="$(reaches "$2" "$3")"
  case "$want" in *'internet?'*) want="${want/ internet\?/}"; got="${got/ internet/}" ;; esac
  if [ "$got" = "${want:+$want }asked" ]; then ok "from $1: ${want:+only }${want:-nothing}"; else bad "from $1: '$got', want '$want'"; fi
}
if [ -z "$(h -n telemetry get deploy grafana --ignore-not-found -o name 2>/dev/null)" ]; then echo "  skip  Grafana's place: telemetry is off"
else only "Grafana's place" telemetry "app.kubernetes.io/name: grafana" "dex loki mimir tempo"; fi
only "the git server's place" stonekey-system "app.kubernetes.io/name: git-server" ""
only "Crossplane's place" crossplane-system "app: crossplane" "control-plane internet?"
only "the place of Crossplane's part for OpenBao" crossplane-system "pkg.crossplane.io/provider: provider-vault" "control-plane openbao"
only "cert-manager's place" cert-manager "app.kubernetes.io/name: cert-manager" "control-plane"
only "Cluster API's place" capi-system "cluster.x-k8s.io/provider: cluster-api" "control-plane"
only "the place of what deploys in Argo CD" argocd "app.kubernetes.io/name: argocd-application-controller" "control-plane"
only "the place of Argo CD's page" argocd "app.kubernetes.io/name: argocd-server" "control-plane dex"
only "the place of what reads git in Argo CD" argocd "app.kubernetes.io/name: argocd-repo-server" "git-server internet?"
# A namespace without rules. The control plane does answer, so above it was the rules.
only "elsewhere" default "app.kubernetes.io/name: e2e" "control-plane internet?"
# These two are Kubernetes' own.
closed="$(h get networkpolicies -A -o json | yq -p json '.items[] | select((.spec | tojson(0)) == "{\"podSelector\":{},\"policyTypes\":[\"Ingress\",\"Egress\"]}") | .metadata.namespace')"
open="$(h get pods -A -o json | yq -p json '.items[].metadata.namespace' | sort -u | grep -vxF -e kube-system -e local-path-storage -e "$closed" | xargs || true)"
if [ -z "$open" ]; then ok "every namespace with a program in it is closed"; else bad "no rule closes: $open"; fi

echo "== workload: tenant workloads on $cluster"
namespaces="$(h -n argocd get applications -l "stonekey.xyz/cluster=$cluster,stonekey.xyz/component=service" \
  -o jsonpath='{range .items[*]}{.metadata.labels.stonekey\.xyz/namespace}{"\n"}{end}' | sort -u)"
[ -n "$namespaces" ] || bad "no tenant applications"
for ns in $namespaces; do
  for d in $(k -n "$ns" get deploy -o name); do
    if k -n "$ns" rollout status "$d" --timeout=5m >/dev/null; then ok "$ns/${d#*/} rolled out"; else bad "$ns/${d#*/} not rolled out"; fi
    # Tenants never share a node with the platform (local/kind/workload.yaml node pools).
    sel="$(k -n "$ns" get "$d" -o go-template='{{range $k, $v := .spec.selector.matchLabels}}{{$k}}={{$v}},{{end}}' | sed 's/,$//')"
    pools="$(for n in $(k -n "$ns" get pods -l "$sel" -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort -u); do
               k get node "$n" -o jsonpath='{.metadata.labels.stonekey\.xyz/node-pool}{"\n"}'; done | sort -u | tr '\n' ' ')"
    [ "$pools" = "tenant " ] && ok "$ns/${d#*/} pods only on tenant nodes" || bad "$ns/${d#*/} pods on node pools: '${pools}'"
    cms="$(k -n "$ns" get "$d" -o jsonpath='{range .spec.template.spec.containers[*].envFrom[*]}{.configMapRef.name}{"\n"}{end}' | grep -- '-bucket$' || true)"
    for cm in $cms; do
      want="$(k -n "$ns" get cm "$cm" -o jsonpath='{.data.BUCKET_NAME}' 2>/dev/null || true)"
      [ -n "$want" ] || { bad "$ns/$cm not delivered to $cluster (provider-kubernetes from the hub)"; continue; }
      sp="$(k -n "$ns" get cm "$cm" -o jsonpath='{.data.STORAGE_PROVIDER}')"
      [ "$sp" = "$storage" ] && ok "$ns/$cm STORAGE_PROVIDER=$sp" || bad "$ns/$cm STORAGE_PROVIDER='$sp', want '$storage'"
      got="$(k -n "$ns" exec "$d" -- printenv BUCKET_NAME 2>/dev/null || true)"
      if [ "$got" = "$want" ]; then ok "$ns/${d#*/} has BUCKET_NAME=$got (from $cm, delivered by the hub)"; else bad "$ns/${d#*/} BUCKET_NAME='$got', want '$want' (from $cm)"; fi
    done
  done
done

echo "== workload: network on $cluster"
want="$(k get nodes --no-headers | wc -l | tr -d ' ')"
got="$(k -n kube-system get ds cilium -o jsonpath='{.status.numberReady}' 2>/dev/null || true)"
[ "$got" = "$want" ] && ok "Cilium runs on all $want nodes" || bad "Cilium runs on '$got' of $want nodes"
[ -z "$(k -n kube-system get ds kindnet --ignore-not-found -o name)" ] && ok "and is the only network" || bad "KIND's own network is still there"
# The gateway and the service run on different nodes. What we send between them has to go through the
# encrypted interface, so count the bytes there.
agent() { # <pod's namespace> <label>: the Cilium pod on the same node
  k -n kube-system get pods -l k8s-app=cilium -o name --field-selector "spec.nodeName=$(k -n "$1" get pods -l "$2" -o jsonpath='{.items[0].spec.nodeName}')"
}
encrypted() { k -n kube-system exec "$1" -c cilium-agent -- cat /sys/class/net/cilium_wg0/statistics/rx_bytes 2>/dev/null || echo 0; }
d="$(k get deploy -A -l app.kubernetes.io/instance=example-api -o jsonpath='{range .items[*]}{.metadata.namespace}{"\n"}{end}' | head -1)"
if [ -z "$d" ]; then bad "no example service, so nothing was sent between nodes"; else
  a="$(agent "$d" app.kubernetes.io/instance=example-api)"
  host="$(k -n "$d" get httproute example-api -o jsonpath='{.spec.hostnames[0]}')"
  kubectl --context "$ctx" -n envoy-gateway-system port-forward service/stonekey-gateway-nodeport 18081:8080 >/dev/null 2>&1 & forward=$!
  for _ in $(seq 15); do curl -sf -o /dev/null --max-time 2 -H "Host: $host" http://127.0.0.1:18081/ && break; sleep 1; done
  before="$(encrypted "$a")"
  # 200 requests of 4 KB. In a header, because nginx drops the connection on an upload. Slower than the gateway's limit for one caller.
  curl -s -o /dev/null --max-time 30 --rate 40/s -H "Host: $host" -H "X-Fill: $(printf '%04000d' 0)" "http://127.0.0.1:18081/?[1-200]" || true
  sent=$(( $(encrypted "$a") - before ))
  kill "$forward"; wait "$forward" 2>/dev/null || true
  [ "$sent" -gt 800000 ] && ok "traffic between nodes is encrypted ($sent bytes)" || bad "traffic between nodes is not encrypted (only $sent of 800000 bytes)"
fi

echo "== workload: what the gateway believes, and tells"
# A service that answers with the headers it got, asked by a stranger who forges them.
k delete ns e2e-gateway --ignore-not-found >/dev/null
k apply -f - >/dev/null <<YAML
{ apiVersion: v1, kind: Namespace, metadata: { name: e2e-gateway, labels: { stonekey.xyz/gateway-access: "true", pod-security.kubernetes.io/enforce: restricted } } }
---
apiVersion: v1
kind: ConfigMap
metadata: { name: echo, namespace: e2e-gateway }
data:
  default.conf: |
    server { listen 8080; location / {
      default_type text/plain; add_header X-Powered-By e2e; add_header Via e2e; add_header X-Own e2e;
      return 200 "forged=[\$http_forwarded\$http_x_real_ip\$http_x_client_geo\$http_x_stonekey_region\$http_x_forwarded_host\$http_x_forwarded_user\$http_x_auth_request_email\$http_x_original_url] from=[\$http_x_forwarded_for] own=[\$http_x_own]"; } }
---
apiVersion: v1
kind: Pod
metadata: { name: echo, namespace: e2e-gateway, labels: { app: echo } }
spec:
  automountServiceAccountToken: false
  nodeSelector: { stonekey.xyz/node-pool: tenant }
  securityContext: { runAsNonRoot: true, seccompProfile: { type: RuntimeDefault } }
  containers:
    - name: echo
      image: $(k get deploy -A -l app.kubernetes.io/instance=example-api -o jsonpath='{.items[0].spec.template.spec.containers[0].image}')
      volumeMounts: [{ name: settings, mountPath: /etc/nginx/conf.d }]
      resources: { limits: { memory: 64Mi } }
      securityContext: { allowPrivilegeEscalation: false, capabilities: { drop: [ALL] } }
  volumes: [{ name: settings, configMap: { name: echo } }]
---
{ apiVersion: v1, kind: Service, metadata: { name: echo, namespace: e2e-gateway }, spec: { selector: { app: echo }, ports: [{ port: 8080 }] } }
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: { name: echo, namespace: e2e-gateway }
spec:
  parentRefs: [{ name: stonekey, namespace: stonekey-gateway }]
  hostnames: [echo.e2e-gateway.stonekey.localhost]
  rules: [{ backendRefs: [{ name: echo, port: 8080 }], filters: [{ type: RequestHeaderModifier, requestHeaderModifier: { set: [{ name: X-Forwarded-For, value: "%DOWNSTREAM_REMOTE_ADDRESS_WITHOUT_PORT%" }] } }] }] # as the chart does
YAML
k -n e2e-gateway wait pod echo --for=condition=Ready --timeout=120s >/dev/null || true
kubectl --context "$ctx" -n envoy-gateway-system port-forward service/stonekey-gateway-nodeport 18082:8080 >/dev/null 2>&1 & forward=$!
ask() { curl -s -i --max-time 5 -H "Host: echo.e2e-gateway.stonekey.localhost" "$@" http://127.0.0.1:18082/ | tr -d '\r'; }
for _ in $(seq 30); do grep -q '^x-own: e2e' <<<"$(ask)" && break; sleep 1; done
got="$(ask -H 'X-Own: mine' -H 'X-Forwarded-For: 192.0.2.66' -H 'Forwarded: for=192.0.2.66' -H 'X-Real-IP: 192.0.2.66' -H 'X-Client-Geo: NA' -H 'X-Stonekey-Region: mars' \
  -H 'X-Forwarded-Host: evil.example.com' -H 'X-Forwarded-User: admin' -H 'X-Auth-Request-Email: admin@example.com' -H 'X-Original-URL: /admin')"
if grep -qE 'forged=\[\] from=\[[0-9a-f.:]+\] own=\[mine\]' <<<"$got" && ! grep -q 192.0.2.66 <<<"$got"; then ok "a service doesn't see what a stranger forged, only the gateway's own"; else bad "forged headers reach a service: $(tail -1 <<<"$got")"; fi
if grep -qi '^x-own: e2e' <<<"$got" && ! grep -qiE '^(server|x-powered-by|via):' <<<"$got"; then ok "and its answer doesn't say what it runs on"; else bad "its answer says what it runs on: $(grep -iE '^(server|x-powered-by|via):' <<<"$got" | xargs)"; fi
# As whatever is in front of the gateway says who calls. 300 requests, 30 at once.
burst() { curl -s --parallel --parallel-max 30 -o /dev/null -w '%{http_code}\n' -H "Host: ${1:-echo.e2e-gateway.stonekey.localhost}" -H "X-Caller-Address: ${2:-192.0.2.1}" "http://127.0.0.1:18082${3:-/}?[1-300]" | sort | uniq -c | xargs; }
got="$(burst)"; other="$(ask -H 'X-Caller-Address: 192.0.2.2')"
if grep -q ' 200 .* 429$' <<<"$got" && grep -q 'from=\[192.0.2.2\]' <<<"$other"; then ok "one caller's burst is cut off ($got), and another is still answered"; else bad "limits per caller: got '$got', then '$(tail -1 <<<"$other")'"; fi
got="$(burst health.stonekey.localhost 192.0.2.1 /healthz)"
if [ "$got" = "300 200" ]; then ok "nobody can make the health check fail with too many requests"; else bad "the health check under load: $got"; fi
# A request that never ends. Without a limit this waits for as long as the caller likes.
t0=$(date +%s); got="$({ printf 'GET / HTTP/1.1\r\nHost: echo'; sleep 20; } | nc -w 20 127.0.0.1 18082 | head -1 | tr -d '\r' || true)"
if grep -q ' 408 ' <<<"$got"; then ok "a caller who never finishes asking is sent away"; else bad "an unfinished request: '$got' after $(( $(date +%s) - t0 ))s"; fi
kill "$forward"; wait "$forward" 2>/dev/null || true
k delete ns e2e-gateway --wait=false >/dev/null

echo "== gitops reconcile (hub Argo CD -> $cluster)"
GITOPS_DIR="${GITOPS_DIR:-$infra/build/gitops}"
svcdir=""
for d in "$GITOPS_DIR"/clusters/kind/*/*/"$cluster"/*/*/*/; do
  case "$d" in */_cluster/*) continue ;; esac
  [ -d "$d" ] && { svcdir="$d"; break; }
done
wait_for() {  # wait_for <seconds> <cmd...>; prints elapsed seconds
  local t0; t0=$(date +%s)
  until "${@:2}" >/dev/null 2>&1; do [ $(( $(date +%s) - t0 )) -lt "$1" ] || return 1; sleep 2; done
  echo $(( $(date +%s) - t0 ))
}
if [ -z "$svcdir" ]; then
  bad "no service folder for $cluster in $GITOPS_DIR"
else
  repo="$(dirname "$svcdir")"; ns="$(basename "$(dirname "$repo")")--$(basename "$repo")"
  deploy="$(k -n "$ns" get deploy -o name | head -1)"
  # 1. Self-heal: drift in the workload cluster is reverted by Argo CD on the hub.
  if [ -n "$deploy" ]; then
    want="$(k -n "$ns" get "$deploy" -o jsonpath='{.spec.replicas}')"
    k -n "$ns" scale "$deploy" --replicas=$((want + 3)) >/dev/null
    if s="$(wait_for 180 sh -c "[ \"\$(kubectl --context $ctx -n $ns get $deploy -o jsonpath='{.spec.replicas}')\" = $want ]")"; then
      ok "self-heal: manual scale of ${deploy#*/} reverted to $want in ${s}s"
    else bad "self-heal: ${deploy#*/} not reverted to $want within 180s"; fi
  fi
  # 2. Repo -> cluster: a bot commit shows up, and its revert is pruned.
  # shellcheck source=gitops-init.sh
  . "$infra/local/scripts/gitops-init.sh"
  probe="e2e-probe-$RANDOM"
  printf 'apiVersion: v1\nkind: Service\nmetadata: { name: %s, namespace: %s }\nspec: { ports: [{ port: 80 }] }\n' "$probe" "$ns" >"$svcdir/zz-$probe.yaml"
  commit_as_bot "$GITOPS_DIR" "e2e: add $probe" >/dev/null
  if s="$(wait_for 180 kubectl --context "$ctx" -n "$ns" get service "$probe")"; then ok "commit -> cluster: $probe applied in ${s}s"
  else bad "commit -> cluster: $probe not applied within 180s"; fi
  rm -f "$svcdir/zz-$probe.yaml"
  commit_as_bot "$GITOPS_DIR" "e2e: remove $probe" >/dev/null
  pruned() { local left; left="$(k -n "$ns" get service "$probe" --ignore-not-found -o name)" && [ -z "$left" ]; }
  if s="$(wait_for 180 pruned)"; then ok "revert -> cluster: $probe pruned in ${s}s"
  else bad "revert -> cluster: $probe not pruned within 180s"; fi
fi

echo "== workload: Postgres"
team=e2e--postgres pg=$team--postgres pg2=e2e--other--postgres
stored() { h -n stonekey-postgres "$@"; }
# <how many run> <namespaces it works in>
operator() { k -n cnpg-system get deploy cnpg-controller-manager -o json 2>/dev/null |
  yq -p json '(.status.readyReplicas // 0 | tostring) + " " + (.spec.template.spec.containers[0].env[] | select(.name == "WATCH_NAMESPACE") | .value)'; }
operator_is() { [ "$(operator)" = "$1" ]; }
off() { local pods; pods="$(k -n cnpg-system get pods -o name)" && [ -z "$pods" ]; }
database() { # <its name on the hub> <tenant>
  h apply -f - >/dev/null <<YAML
apiVersion: platform.stonekey.xyz/v1alpha1
kind: StoredPostgres
metadata: { name: $1, namespace: stonekey-postgres, labels: { stonekey.xyz/tenant: $2, stonekey.xyz/logical-name: main, stonekey.xyz/cluster: $cluster } }
spec: { cluster: $cluster, tenant: $2, name: main, majorVersion: "18", cpu: 50m, memory: 256Mi, diskSize: 1Gi }
YAML
}
is_ready() { stored wait storedpostgreses.platform.stonekey.xyz "$1" --for=condition=Ready --timeout="${2:-300}s" >/dev/null; }
claim() { # apply, or delete: as the renderer writes it for the service api
  h "$@" -f - >/dev/null <<YAML
apiVersion: platform.stonekey.xyz/v1alpha1
kind: Postgres
metadata: { name: $cluster--main, namespace: $team, labels: { stonekey.xyz/tenant: $team, stonekey.xyz/service: api, stonekey.xyz/logical-name: main, stonekey.xyz/cluster: $cluster } }
spec: { majorVersion: "18" }
YAML
}
service() { # <name>: a service of the team, as the chart makes one. The second certificate lasts only minutes, to see a new one come
  { echo "{ apiVersion: v1, kind: ServiceAccount, metadata: { name: $1, namespace: $team } }"; echo ---
    cat <<YAML
apiVersion: v1
kind: Pod
metadata: { name: $1, namespace: $team, labels: { app.kubernetes.io/instance: $1 } }
spec:
  serviceAccountName: $1
  automountServiceAccountToken: false
  terminationGracePeriodSeconds: 1
  nodeSelector: { stonekey.xyz/node-pool: tenant }
  securityContext: { runAsNonRoot: true, runAsUser: 2000, runAsGroup: 2000, supplementalGroups: [0], seccompProfile: { type: RuntimeDefault } }
  containers:
    - name: $1
      image: $(k -n "$pg" get clusters.postgresql.cnpg.io main -o jsonpath='{.spec.imageName}')
      command: [sleep, infinity]
      env: [{ name: PGCONNECT_TIMEOUT, value: "5" }]
      envFrom: [{ configMapRef: { name: main-postgres } }]
      securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: [ALL] } }
      volumeMounts: [{ name: login, mountPath: /secrets/main-postgres, readOnly: true }, { name: short, mountPath: /secrets/short, readOnly: true }]
  volumes:
    - { name: login, csi: { driver: secrets-store.csi.k8s.io, readOnly: true, volumeAttributes: { secretProviderClass: main-postgres-secret } } }
    - { name: short, csi: { driver: secrets-store.csi.k8s.io, readOnly: true, volumeAttributes: { secretProviderClass: short } } }
YAML
  } | k apply -f - >/dev/null
}
# As the service, with the variables from its ConfigMap. <pod> <sql> [<variable=value>...]
# At most 10 seconds: a query the network is taken away from would hang for 15 minutes.
as() { k -n "$team" exec "$1" -- env "${@:3}" timeout 10 psql -qtAc "$2" 2>&1 || true; }
reads() { [ "$(as api "select * from mine")" = 1 ]; }
# As an admin.
sql() { k -n "$1" exec main-1 -c postgres -- psql -qtA app -c "$2" 2>&1; }
kept() { [ "$(sql "$pg" "select * from e2e")" = kept ]; }
forget() { # as somebody who means it
  claim delete --ignore-not-found --timeout=120s || true
  h delete ns "$team" --ignore-not-found "$@" >/dev/null; k delete ns "$team" --ignore-not-found "$@" >/dev/null
  stored delete storedpostgreses.platform.stonekey.xyz e2e e2e-other --ignore-not-found >/dev/null
  for n in "$pg" "$pg2"; do k get ns "$n" >/dev/null 2>&1 || continue; k annotate ns "$n" --overwrite stonekey.xyz/allow-delete="end-to-end check" >/dev/null
    # The database's pod first: for that one alone, the namespace would take 15 minutes.
    k -n "$n" delete clusters.postgresql.cnpg.io --all >/dev/null 2>&1; k -n "$n" wait pod --all --for=delete --timeout=60s >/dev/null 2>&1 || true
    # Only the operator can finish removing a login, and it is off after the last database.
    for role in $(k -n "$n" get databaseroles.postgresql.cnpg.io -o name); do k -n "$n" delete "$role" --wait=false >/dev/null; k -n "$n" patch "$role" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true; done
    k delete ns "$n" "$@" >/dev/null; done
}
others="$(stored get storedpostgreses.platform.stonekey.xyz -o json | C="$cluster" yq -p json '.items[] | select(.spec.cluster == strenv(C) and .metadata.name != "e2e*") | .metadata.name' | xargs)"
forget
if [ -n "$others" ]; then echo "  skip  Postgres, as the operator is in use: $others"
elif ! wait_for 180 off >/dev/null; then bad "without a database the operator should be off: '$(operator)'"
else
  ok "without a database the operator is off"
  database e2e e2e--postgres
  if is_ready e2e; then ok "a database is made, with its namespace and its authority"; else bad "no database: $(stored get objects.kubernetes.m.crossplane.io -o yaml | yq '.items[].status.conditions[] | select(.status == "False") | .message')"; fi
  if operator_is "1 $pg"; then ok "the operator runs, in $pg only"; else bad "the operator: '$(operator)', want '1 $pg'"; fi
  synced() { [ "$(h -n argocd get app "$cluster--postgres-operator" -o jsonpath='{.status.sync.status} {.status.health.status}')" = "Synced Healthy" ]; }
  if wait_for 120 synced >/dev/null; then ok "and Argo CD leaves it on"; else bad "Argo CD and Crossplane don't agree on the operator"; fi
  may() { k auth can-i "$@" --as=system:serviceaccount:cnpg-system:cnpg-manager 2>/dev/null; }
  tenant="$(echo "$namespaces" | head -1)"
  if [ "$(may get secrets -n "$pg") $(may get secrets -n "$tenant") $(may get secrets -n kube-system) $(may create pods --subresource=exec -n "$pg") $(may patch validatingwebhookconfigurations)" = "yes no no no no" ]; then
    ok "it can read a Secret there, and in no other namespace, and run no command in a pod"
  else bad "the operator may do more, or less, than it should"; fi

  if [ -n "$(h get registeredcluster "$cluster" --ignore-not-found -o name)" ]; then # elsewhere Crossplane is an admin
    # A role can't say which namespaces and bindings, so a policy does.
    there() { k --as=system:serviceaccount:crossplane-system:crossplane "$@" --dry-run=server 2>&1 || true; }
    binding=(create rolebinding e2e --clusterrole=stonekey-crossplane-postgres) only="only do this in a team's namespace for databases"
    if grep -q "$only" <<<"$(there create ns e2e--other)" && grep -q "$only" <<<"$(there -n kube-system "${binding[@]}" --serviceaccount=crossplane-system:crossplane)" &&
      grep -q "These rights are for" <<<"$(there -n "$pg" "${binding[@]}" --serviceaccount=default:default)"; then ok "Crossplane may make a namespace or a binding for databases, and no other"
    else bad "Crossplane may make a namespace or a binding that isn't for databases"; fi
  fi

  sql "$pg" "create table e2e as select 'kept'" >/dev/null
  k -n "$pg" delete pod main-1 >/dev/null
  if wait_for 180 kept >/dev/null; then ok "a row is still there with a new pod"; else bad "the row is gone: $(sql "$pg" "select * from e2e")"; fi
  if [ "$(sql "$pg" "select count(*) from pg_authid where rolpassword is not null")" = 0 ]; then ok "nobody has a password"; else bad "a role has a password"; fi

  pod() { k -n "$pg" get pod main-1 -o jsonpath='{.metadata.uid} {.status.containerStatuses[0].restartCount}'; }
  before="$(pod)"; database e2e-other e2e--other
  if is_ready e2e-other && [ "$(pod)" = "$before" ]; then ok "another team's first database doesn't interrupt it"; else bad "the other team's database isn't ready, or the first one started again"; fi
  # From one team's database to the other's: by network, and with the rights of its pod. The same connection from the operator's place is let through.
  other="$(k -n "$pg2" get pod main-1 -o jsonpath='{.status.podIP}')"
  said="$(k -n "$pg" exec main-1 -c postgres -- env PGCONNECT_TIMEOUT=5 psql "host=$other user=streaming_replica dbname=postgres sslmode=require" -c "select 1" 2>&1 || true)"
  if grep -q "timeout expired" <<<"$said"; then ok "a database can't reach another team's"; else bad "a database got an answer from another team's: $said"; fi
  its() { k auth can-i "$@" -n "$pg2" --as="system:serviceaccount:$pg:main" 2>/dev/null; }
  if [ "$(its get secrets) $(its get secrets/main-certificates) $(its get clusters.postgresql.cnpg.io) $(its patch clusters.postgresql.cnpg.io) $(its create pods)" = "no no no no no" ]; then ok "nor read or change anything of it in Kubernetes"; else bad "a database's pod has rights in another team's namespace"; fi

  # A service with a claim, as far as it goes without the renderer.
  for c in h k; do $c create ns "$team" >/dev/null; done
  claim apply
  if h -n "$team" wait postgreses.platform.stonekey.xyz "$cluster--main" --for=condition=Ready --timeout=180s >/dev/null; then ok "a claim on it is ready"; else bad "the claim isn't ready"; fi
  k -n "$team" get secretproviderclass main-postgres-secret -o yaml | yq 'del(.metadata) | .metadata = {"name": "short", "namespace": "'"$team"'"} | .spec.parameters.objects |= sub("ttl: 1h", "ttl: 4m")' | k apply -f - >/dev/null
  service api; service web
  k -n "$team" wait pod api --for=condition=Ready --timeout=120s >/dev/null || bad "the service doesn't start: $(k -n "$team" get events --field-selector type=Warning,involvedObject.name=api -o jsonpath='{.items[-1:].message}')"
  serial() { k -n "$team" exec api -- cat /secrets/short/login.pem | openssl x509 -noout -serial; }
  first="$(serial)"
  as api "create table mine as select 1" >/dev/null
  if wait_for 30 reads >/dev/null; then ok "the service signs in without a password, writes a row and reads it back"; else bad "the service can't use its database: $(as api "select * from mine")"; fi
  if [ "$(as api "select count(*) from pg_roles where rolname = current_user and (rolsuper or rolcreaterole or rolcreatedb or rolreplication or rolbypassrls)")" = 0 ]; then ok "and is no administrator"; else bad "the service's login may do too much"; fi
  turned="$(as api "select 1" PGPASSWORD=x PGSSLCERT=/none PGSSLKEY=/none; as api "select 1" PGSSLMODE=disable; for u in postgres app streaming_replica; do as api "select 1" PGUSER=$u; done)"
  if [ "$(grep -c "requires a valid client certificate\|no encryption\|certificate authentication failed" <<<"$turned")" = 5 ]; then ok "refused: a password, no encryption, and any other login"; else bad "one of these got in: $turned"; fi
  # Another service of the team: OpenBao refuses it the certificate, and the network the way in.
  denied() { grep -q "invalid subject" <<<"$(k -n "$team" get events --field-selector type=Warning,involvedObject.name=web -o jsonpath='{.items[*].message}')"; }
  if wait_for 60 denied >/dev/null; then ok "another service of the team gets no certificate"; else bad "OpenBao didn't refuse the other service"; fi
  # The same connection from two pods. Only the one that is this service gets an answer.
  knocks() { k -n "$2" run knocks --rm -i --quiet --restart=Never --labels="app.kubernetes.io/instance=$1" --image="$(k -n "$pg" get clusters.postgresql.cnpg.io main -o jsonpath='{.spec.imageName}')" \
    --override-type=strategic --overrides="$(restricted knocks)" --env=PGCONNECT_TIMEOUT=5 --command -- psql "host=main-rw.$pg.svc user=$team--api dbname=app sslmode=require" -c "select 1" 2>&1 || true; }
  # It can take a moment until the network knows a new pod, so the service may try again. The others get one try, after that.
  let_in() { grep -q "valid client certificate" <<<"$(knocks api "$team")"; }
  if ! wait_for 60 let_in >/dev/null; then bad "the network doesn't let the service in: $(knocks api "$team")"
  else
    web="$(knocks web "$team")" elsewhere="$(knocks api default)"
    if grep -q "timeout expired" <<<"$web" && grep -q "timeout expired" <<<"$elsewhere"; then ok "and only the service itself gets to the database over the network"
    else bad "the network lets in another service ($web), or the same name in another namespace ($elsewhere)"; fi
  fi
  if [ -z "$(k get secrets -n "$team" -o name)" ]; then ok "no Secret in the team's namespace"; else bad "there is a Secret in the team's namespace"; fi
  renewed() { local now; now="$(serial)" && [ "$now" != "$first" ]; }
  if s="$(wait_for 300 renewed)" && [ "$(as api "select 2" PGSSLCERT=/secrets/short/login.pem PGSSLKEY=/secrets/short/login.pem)" = 2 ]; then ok "a new certificate is there after ${s}s, without a restart, and works"; else bad "no new certificate, or it doesn't work"; fi
  claim delete --timeout=120s
  cut_off() { grep -q "timeout expired" <<<"$(as api "select 1")"; }
  # Seconds on a healthy hub. Kubernetes' controller manager there passes the removal on, so it waits for that one.
  if s="$(wait_for 300 cut_off)"; then ok "without its claim the service can't connect, ${s}s later"; else bad "five minutes after its claim went, the service still connects: $(as api "select 1")"; fi
  if [ "$(sql "$pg" "select * from mine")" = 1 ]; then ok "and its row is still there"; else bad "its row went with the claim"; fi
  claim apply
  if wait_for 180 reads >/dev/null; then ok "claimed again, the service reads its row"; else bad "claimed again, the service can't read its row: $(as api "select * from mine")"; fi
  claim delete --timeout=120s

  for what in "ns $pg" "-n $pg clusters.postgresql.cnpg.io main" "crd clusters.postgresql.cnpg.io"; do
    # shellcheck disable=SC2086 # a kind and a name
    said="$(k delete --dry-run=server $what 2>&1 || true)"
    if grep -q "deletes its databases" <<<"$said"; then ok "not deleted by accident: $what"; else bad "$what could be deleted: $said"; fi
  done
  stored delete storedpostgreses.platform.stonekey.xyz e2e --timeout=120s >/dev/null
  if kept; then ok "without its file on the hub the database is still there"; else bad "the database went with its file"; fi
  database e2e e2e--postgres
  if is_ready e2e && wait_for 60 kept >/dev/null; then ok "and is found again, with its row"; else bad "the database isn't found again"; fi

  stored delete storedpostgreses.platform.stonekey.xyz e2e e2e-other >/dev/null
  if s="$(wait_for 180 operator_is "0 cnpg-system")"; then ok "without the last database the operator is off after ${s}s"; else bad "the operator still runs: '$(operator)'"; fi
  forget --wait=false
fi

echo "== audit trail: what is done by hand"
if [ -z "$(h -n audit get daemonset audit --ignore-not-found -o name 2>/dev/null)" ]; then echo "  skip  telemetry is off"
else
  name="audit-e2e-$RANDOM"
  # Looked for as the platform team would, in Loki.
  audited() { grep -q '"values"' <<<"$(h -n telemetry exec deploy/grafana -c grafana -- curl -s -m 10 -G -H "X-Scope-OrgID: audit" --data-urlencode "query={service_name=\"kubernetes\", k8s_cluster_name=\"$1\"} |= \"$name\"${2:+ $2}" \
    http://loki:3100/loki/api/v1/query_range)"; }
  for at in "$cluster" hub; do
    on() { if [ "$at" = hub ]; then h "$@"; else k "$@"; fi; }
    on -n default create secret generic "$name" --from-literal=value="$name-value" >/dev/null
    on -n default get secret "$name" >/dev/null; on -n default delete secret "$name" >/dev/null
    if wait_for 90 audited "$at" '|= "\"verb\":\"create\"" |= "kubernetes-admin"' >/dev/null && wait_for 30 audited "$at" '|= "\"verb\":\"get\""' >/dev/null &&
      wait_for 30 audited "$at" '|= "\"verb\":\"delete\""' >/dev/null; then ok "$at: who made, read and deleted a Secret"
    else bad "$at: a Secret made, read and deleted by hand is not all in the audit trail"; fi
    # Among the Secrets only: these searches are commands in a pod, so they are recorded too.
    if audited "$at" "|= \"\\\"resource\\\":\\\"secrets\\\"\" |= \"$name-value\"" || audited "$at" "|= \"\\\"resource\\\":\\\"secrets\\\"\" |= \"$(printf %s "$name-value" | base64)\""; then bad "$at: its value is in the audit trail"; else ok "$at: not what was in it"; fi
  done
fi

echo "== hub: every Crossplane package comes from git"
strays="$(h get providers.pkg.crossplane.io,functions.pkg.crossplane.io -o yaml | yq '.items[].metadata | select(.annotations."argocd.argoproj.io/tracking-id" == null) | .name' | xargs)"
if [ -z "$strays" ]; then ok "Crossplane added none by itself"; else bad "without a pinned version: $strays"; fi

echo "== hub: nothing repairs the same object without end"
loops="$(busy)"
# About once an hour Crossplane writes all its definitions again, in one go. A loop is still busy in the next minute.
if [ -n "$loops" ]; then since=$(date +%s); writes0="$(writes)"; sleep 60; loops="$(busy)"; fi
if [ -z "$loops" ]; then ok "no kind is written more than 5 times a second"; else bad "written all the time: $loops"; fi

[ "$fail" = 0 ] && echo "PASS ($ctx, via $hub)" || { echo "FAILED ($ctx, via $hub)"; exit 1; }
