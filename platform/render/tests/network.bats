#!/usr/bin/env bats
# The hub's network rules (docs/platform/hub-network.md), judged the way Kubernetes does: a connection needs the rules of both ends.
# Whether the hub's network keeps to them is for the cluster test (local/scripts/e2e.sh).

setup_file() {
  local infra; infra="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"; export ALL="$BATS_FILE_TMPDIR/all.json" JUDGE="$BATS_FILE_TMPDIR/judge.py"
  # All that goes to the hub, whole folders, so that a new part is judged too.
  find "$infra"/platform/{hub,telemetry,cluster-api} "$infra"/local/{emulators,machines} "$infra/local/manifests/git-server.yaml" -name '*.yaml' ! -path '*/tests/*' -print0 |
    xargs -0 yq -o json -I0 'select(tag == "!!map") | select(.kind)' >"$ALL"
  cat >"$JUDGE" <<'PY'
import ipaddress, json, os, sys
objects = [json.loads(line) for line in open(os.environ["ALL"])]
rules = [o for o in objects if o["kind"] == "NetworkPolicy"]
pods = {}  # <namespace>/<name>: labels. First those in these manifests, then the others they talk to
for o in objects:
    if o["kind"] in ("Deployment", "DaemonSet", "StatefulSet", "Job", "CronJob"):
        spec = o["spec"]["jobTemplate"]["spec"] if o["kind"] == "CronJob" else o["spec"]
        pods[o["metadata"]["namespace"] + "/" + o["metadata"]["name"]] = spec["template"].get("metadata", {}).get("labels", {})
    elif o["kind"] in ("Provider", "Function"):  # Crossplane makes these pods, with this label
        pods["crossplane-system/" + o["metadata"]["name"]] = {"pkg.crossplane.io/" + o["kind"].lower(): o["metadata"]["name"]}
name = lambda n: {"app.kubernetes.io/name": n}
capi = lambda n: {"cluster.x-k8s.io/provider": n}
pods.update({  # from their charts and packages
    "argocd/controller": name("argocd-application-controller"), "argocd/server": name("argocd-server"), "argocd/applicationsets": name("argocd-applicationset-controller"),
    "argocd/repo-server": name("argocd-repo-server"), "argocd/redis": name("argocd-redis"), "argocd/redis-secret": name("argocd-redis-secret-init"),
    "crossplane-system/crossplane": {"app": "crossplane"},
    "cert-manager/cert-manager": name("cert-manager"), "cert-manager/cainjector": name("cainjector"), "cert-manager/webhook": name("webhook"),
    "capi-operator-system/operator": name("cluster-api-operator"), "capi-system/core": capi("cluster-api"), "capd-system/docker": capi("infrastructure-docker"),
    "capi-kubeadm-bootstrap-system/bootstrap": capi("bootstrap-kubeadm"), "capi-kubeadm-control-plane-system/control-plane": capi("control-plane-kubeadm")})
ours = list(pods)
pods.update({
    "kube-system/dns": {"k8s-app": "kube-dns"},
    "default/other": {}, "telemetry/other": {}, "openbao/other": {}})
def matches(selector, labels):
    for e in selector.get("matchExpressions", []):
        assert e["operator"] in ("Exists", "In"), e
        if e["key"] not in labels or labels[e["key"]] not in e.get("values", [labels[e["key"]]]): return False
    return all(labels.get(k) == v for k, v in selector.get("matchLabels", {}).items())
def peer_is(peer, own, other):  # <the rule's namespace> <pod or address>
    if other not in pods:
        block, ip = peer.get("ipBlock"), ipaddress.ip_address(other)
        return bool(block) and ip in ipaddress.ip_network(block["cidr"]) and not any(ip in ipaddress.ip_network(x) for x in block.get("except", []))
    if "ipBlock" in peer: return peer_is(peer, own, "10.244.0.9")
    ns = other.split("/")[0]
    if "namespaceSelector" in peer:
        if not matches(peer["namespaceSelector"], {"kubernetes.io/metadata.name": ns}): return False
    elif ns != own: return False
    return matches(peer.get("podSelector", {}), pods[other])
def allows(way, pod, other, port, proto):
    if pod not in pods: return True
    ns = pod.split("/")[0]
    mine = [r for r in rules if r["metadata"]["namespace"] == ns and way in r["spec"]["policyTypes"] and matches(r["spec"]["podSelector"], pods[pod])]
    side, key = ("to", "egress") if way == "Egress" else ("from", "ingress")
    return not mine or any(
        (not r.get("ports") or any(p["port"] == port and p.get("protocol", "TCP") == proto for p in r["ports"])) and
        (not r.get(side) or any(peer_is(p, ns, other) for p in r[side])) for m in mine for r in m["spec"].get(key) or [])
def judge(a, b, port, proto="TCP"): return allows("Egress", a, b, port, proto) and allows("Ingress", b, a, port, proto)
if sys.argv[1] == "unlisted":  # programs that only the rule that closes everything is about, or the one for every plugin
    for pod in ours:
        if not any(r["spec"]["podSelector"] and r["metadata"]["name"] != "plugins" and r["metadata"]["namespace"] == pod.split("/")[0] and matches(r["spec"]["podSelector"], pods[pod]) for r in rules): print(pod)
elif sys.argv[1] == "open":  # namespaces with a program and no rule that closes both ways for all. "clusters" only has descriptions in it
    installed = {o["spec"]["destination"]["namespace"] for o in objects if o["kind"] == "Application" and o["spec"]["destination"].get("server") == "https://kubernetes.default.svc"}
    closed = {r["metadata"]["namespace"] for r in rules if r["spec"]["podSelector"] == {} and set(r["spec"]["policyTypes"]) == {"Ingress", "Egress"} and not r["spec"].get("ingress") and not r["spec"].get("egress")}
    print(*sorted(({p.split("/")[0] for p in ours} | installed) - closed - {"clusters"}))
else:
    for line in sys.stdin:
        if not line.strip(): continue
        a, b, port = line.split()[:3]; port, _, proto = port.partition("/")
        if judge(a, b, int(port), proto or "TCP") != (sys.argv[1] == "yes"): print(line.strip())
PY
}
all_are() { local wrong; wrong="$(python3 "$JUDGE" "$1")"; [ -z "$wrong" ] || { echo "should be '$1':"; echo "$wrong"; false; }; }

# 172.18.0.5 stands for a node: the hub's own, whose control plane is at 6443, or a workload cluster's. 10.244.0.9 is some other pod's address.
@test "network: everything OpenBao, telemetry and audit need is open" {
  all_are yes <<'LIST'
crossplane-system/provider-vault openbao/openbao 8200
172.18.0.5 openbao/openbao 8200                          the clusters' secrets drivers
10.89.0.5 openbao/openbao 8200                           the same, with Podman
telemetry/hub-metrics openbao/openbao 8200
openbao/openbao-backup openbao/openbao 8200
openbao/openbao dex/dex 5556
openbao/openbao 172.18.0.5 6443
openbao/openbao-backup 172.18.0.9 4566                   its bucket
172.18.0.5 telemetry/gateway 8080                        the clusters' collectors
audit/audit telemetry/gateway 8080
telemetry/hub-metrics telemetry/gateway 8080
telemetry/gateway telemetry/loki 3100
telemetry/gateway telemetry/mimir 8080
telemetry/gateway telemetry/tempo 4318
telemetry/grafana telemetry/loki 3100
telemetry/grafana telemetry/mimir 8080
telemetry/grafana telemetry/tempo 3200
telemetry/grafana dex/dex 5556
telemetry/grafana-workspaces telemetry/grafana 3000
telemetry/grafana-workspaces 172.18.0.5 6443
telemetry/hub-metrics 172.18.0.5 6443
telemetry/hub-metrics telemetry/loki 3100
telemetry/hub-metrics telemetry/mimir 8080
telemetry/hub-metrics telemetry/tempo 3200
telemetry/hub-metrics argocd/controller 8082
telemetry/hub-metrics argocd/server 8083
telemetry/hub-metrics argocd/applicationsets 8080
telemetry/hub-metrics crossplane-system/provider-aws-s3 8080
telemetry/hub-metrics cert-manager/cert-manager 9402
LIST
  for pod in openbao/openbao openbao/openbao-backup audit/audit telemetry/{gateway,grafana,grafana-workspaces,hub-metrics}; do echo "$pod kube-system/dns 53/UDP"; echo "$pod kube-system/dns 53"; done | all_are yes
}

@test "network: and nothing else is" {
  all_are no <<'LIST'
telemetry/grafana openbao/openbao 8200
telemetry/grafana argocd/server 8080
telemetry/grafana 172.18.0.5 6443
telemetry/grafana 10.96.0.1 443
telemetry/grafana stonekey-system/git-server 8080
telemetry/grafana 140.82.121.4 443                       the internet
telemetry/grafana 169.254.169.254 80                     a cloud's metadata address
telemetry/grafana telemetry/gateway 8080
telemetry/grafana telemetry/hub-metrics 13133
default/other telemetry/loki 3100
default/other telemetry/grafana 3000
default/other telemetry/gateway 8080
default/other openbao/openbao 8200
crossplane-system/provider-aws-s3 openbao/openbao 8200
10.244.0.9 openbao/openbao 8200                          another pod, by the node's port
10.244.0.9 telemetry/gateway 8080
172.18.0.5 telemetry/loki 3100
172.18.0.5 telemetry/grafana 3000
telemetry/hub-metrics argocd/server 8080
telemetry/grafana-workspaces openbao/openbao 8200
telemetry/grafana-workspaces telemetry/loki 3100
telemetry/loki 140.82.121.4 443
telemetry/loki kube-system/dns 53/UDP
telemetry/gateway 140.82.121.4 443
audit/audit openbao/openbao 8200
audit/audit 172.18.0.5 6443
openbao/openbao 140.82.121.4 443
openbao/openbao 172.18.0.9 4566
openbao/openbao-backup 140.82.121.4 443
openbao/openbao-backup 172.18.0.5 6443
openbao/openbao 140.82.121.4 6443
telemetry/other telemetry/loki 3100
openbao/other openbao/openbao 8200
LIST
}

@test "network: everything Dex, the git server and Crossplane need is open" {
  all_are yes <<'LIST'
argocd/server dex/dex 5556
172.18.0.5 dex/dex 5556                                  the clusters' traffic maps
dex/dex 140.82.121.4 443                                 GitHub
argocd/repo-server stonekey-system/git-server 8080
172.18.0.5 crossplane-system/crossplane 9443             the control plane's checks and conversions
172.18.0.5 crossplane-system/provider-aws-s3 9443
crossplane-system/crossplane 172.18.0.5 6443
crossplane-system/crossplane 140.82.121.4 443            its packages
crossplane-system/crossplane crossplane-system/function-go-templating 9443
crossplane-system/provider-aws-s3 172.18.0.5 6443
crossplane-system/provider-aws-s3 140.82.121.4 443       the cloud
crossplane-system/provider-gcp-storage 140.82.121.4 443
crossplane-system/provider-aws-s3 172.18.0.9 4566        its stand-in
crossplane-system/provider-kubernetes 172.18.0.5 6443
crossplane-system/provider-kubernetes 172.18.0.9 7443    a local cluster's control plane
crossplane-system/provider-vault openbao/openbao 8200
LIST
  for pod in dex/dex crossplane-system/{crossplane,provider-aws-s3,provider-kubernetes,provider-vault}; do echo "$pod kube-system/dns 53/UDP"; done | all_are yes
}

@test "network: and nothing else is, for them" {
  all_are no <<'LIST'
default/other dex/dex 5556
default/other stonekey-system/git-server 8080
default/other crossplane-system/crossplane 9443
default/other crossplane-system/function-go-templating 9443
10.244.0.9 dex/dex 5556
argocd/repo-server dex/dex 5556
argocd/server stonekey-system/git-server 8080
172.18.0.5 stonekey-system/git-server 8080
172.18.0.5 crossplane-system/function-go-templating 9443
dex/dex 172.18.0.5 6443
dex/dex openbao/openbao 8200
dex/dex argocd/server 8080
dex/dex 169.254.169.254 443                              a cloud's metadata address
stonekey-system/git-server 140.82.121.4 443
stonekey-system/git-server 172.18.0.5 6443
crossplane-system/crossplane openbao/openbao 8200
crossplane-system/crossplane argocd/server 8080
crossplane-system/crossplane 169.254.169.254 443
crossplane-system/function-go-templating 172.18.0.5 6443
crossplane-system/function-go-templating 140.82.121.4 443
crossplane-system/function-go-templating kube-system/dns 53/UDP
crossplane-system/provider-kubernetes 140.82.121.4 443
crossplane-system/provider-kubernetes openbao/openbao 8200
crossplane-system/provider-vault 140.82.121.4 443
crossplane-system/provider-aws-s3 172.18.0.9 7443
crossplane-system/provider-aws-s3 169.254.169.254 443
LIST
}

@test "network: everything cert-manager and Cluster API need is open" {
  { for pod in cert-manager/{cert-manager,cainjector,webhook} capi-operator-system/operator capi-system/core capi-kubeadm-bootstrap-system/bootstrap capi-kubeadm-control-plane-system/control-plane capd-system/docker; do
      echo "$pod 172.18.0.5 6443"   # the hub's control plane
    done
    for pod in capi-operator-system/operator capi-system/core capi-kubeadm-bootstrap-system/bootstrap capi-kubeadm-control-plane-system/control-plane capd-system/docker; do
      echo "172.18.0.5 $pod 9443"   # its checks and conversions
      echo "$pod kube-system/dns 53/UDP"
    done
    for pod in capi-system/core capi-kubeadm-bootstrap-system/bootstrap capi-kubeadm-control-plane-system/control-plane capd-system/docker; do echo "$pod 172.18.0.9 7443"; done   # a local cluster
    echo "172.18.0.5 cert-manager/webhook 10250"
    echo "capi-operator-system/operator 140.82.121.4 443"   # the parts it installs
  } | all_are yes
}

@test "network: and nothing else is, for them either" {
  for pod in cert-manager/{cert-manager,cainjector,webhook} capi-operator-system/operator capi-system/core capi-kubeadm-bootstrap-system/bootstrap capi-kubeadm-control-plane-system/control-plane capd-system/docker; do
    echo "$pod openbao/openbao 8200"; echo "$pod argocd/server 8080"; echo "$pod stonekey-system/git-server 8080"; echo "$pod 169.254.169.254 443"
    echo "default/other $pod 9443"; echo "default/other $pod 10250"; echo "default/other $pod 9402"; echo "10.244.0.9 $pod 9443"
    [ "$pod" = capi-operator-system/operator ] || echo "$pod 140.82.121.4 443"
  done | all_are no
  all_are no <<'LIST'
cert-manager/cert-manager kube-system/dns 53/UDP
cert-manager/cert-manager 172.18.0.9 7443
capi-operator-system/operator 172.18.0.9 7443
172.18.0.5 cert-manager/cert-manager 9402
LIST
}

@test "network: everything Argo CD needs is open" {
  all_are yes <<'LIST'
argocd/controller argocd/repo-server 8081
argocd/controller argocd/redis 6379
argocd/controller 172.18.0.5 6443
argocd/controller 172.18.0.9 7443                        a local cluster's control plane
argocd/server argocd/repo-server 8081
argocd/server argocd/redis 6379
argocd/server dex/dex 5556
argocd/server 172.18.0.5 6443
argocd/server 172.18.0.9 7443
argocd/applicationsets argocd/repo-server 8081
argocd/applicationsets 172.18.0.5 6443
argocd/repo-server argocd/redis 6379
argocd/repo-server stonekey-system/git-server 8080
argocd/repo-server 140.82.121.4 443                      GitHub and the charts
argocd/redis-secret 172.18.0.5 6443
telemetry/hub-metrics argocd/repo-server 8084
LIST
  for pod in argocd/{controller,server,applicationsets,repo-server}; do echo "$pod kube-system/dns 53/UDP"; done | all_are yes
}

@test "network: and nothing else is, for it" {
  for pod in argocd/{controller,server,applicationsets,repo-server,redis,redis-secret}; do
    echo "$pod openbao/openbao 8200"; echo "$pod crossplane-system/crossplane 9443"; echo "$pod telemetry/grafana 3000"; echo "$pod 169.254.169.254 443"; echo "$pod 140.82.121.4 80"
    for port in 6379 7000 8080 8081 8082 8083 8084; do echo "default/other $pod $port"; echo "10.244.0.9 $pod $port"; echo "172.18.0.5 $pod $port"; done
    [ "$pod" = argocd/repo-server ] || { echo "$pod 140.82.121.4 443"; echo "$pod stonekey-system/git-server 8080"; }
    [ "$pod" = argocd/server ] || { echo "$pod dex/dex 5556"; echo "$pod argocd/server 8080"; }
  done | all_are no
  all_are no <<'LIST'
argocd/repo-server 172.18.0.5 6443                       it runs what is in charts
argocd/repo-server 172.18.0.9 7443
argocd/applicationsets argocd/redis 6379
argocd/applicationsets 172.18.0.9 7443
argocd/redis 172.18.0.5 6443
argocd/redis kube-system/dns 53/UDP
telemetry/grafana argocd/server 8080
LIST
}

@test "network: Argo CD is closed after it has its list, and opened before the list goes" {
  [ "$(yq -N 'select(.kind == "NetworkPolicy") | .metadata.name + " " + (.metadata.annotations."argocd.argoproj.io/sync-wave" // "0")' "$BATS_TEST_DIRNAME/../../hub/argocd/network.yaml" | grep -v ' 0$')" = "closed 1" ]
  # Its chart's rules let everyone in. Rules add up, so they have to stay off.
  [ "$(yq '.global.networkPolicy.create' "$BATS_TEST_DIRNAME/../../../local/values/argocd-values.yaml")" = false ]
}

# A new part of the hub, here or from a chart, can't be forgotten: local/scripts/e2e.sh asks the hub itself the same.
@test "network: every namespace on the hub with a program in it is closed, and each program has its own list" {
  [ "$(python3 "$JUDGE" open)" = "" ]
  [ "$(python3 "$JUDGE" unlisted)" = "" ]
}
