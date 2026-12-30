#!/usr/bin/env bats
# The hub's network rules (docs/platform/hub-network.md), judged the way Kubernetes does: a connection needs the rules of both ends.
# Whether the hub's network keeps to them is for the cluster test (local/scripts/e2e.sh).

setup_file() {
  local infra="$BATS_TEST_DIRNAME/../../.."; export ALL="$BATS_FILE_TMPDIR/all.json" JUDGE="$BATS_FILE_TMPDIR/judge.py"
  yq -o json -I0 'select(.kind)' "$infra"/platform/telemetry/*.yaml "$infra"/local/emulators/openbao/*.yaml >"$ALL"
  cat >"$JUDGE" <<'PY'
import ipaddress, json, os, sys
objects = [json.loads(line) for line in open(os.environ["ALL"])]
rules = [o for o in objects if o["kind"] == "NetworkPolicy"]
pods = {}  # <namespace>/<name>: labels. First those in these manifests, then the others they talk to
for o in objects:
    if o["kind"] in ("Deployment", "DaemonSet", "CronJob"):
        spec = o["spec"]["jobTemplate"]["spec"] if o["kind"] == "CronJob" else o["spec"]
        pods[o["metadata"]["namespace"] + "/" + o["metadata"]["name"]] = spec["template"].get("metadata", {}).get("labels", {})
ours = list(pods)
name = lambda n: {"app.kubernetes.io/name": n}
pods.update({
    "dex/dex": name("dex"), "kube-system/dns": {"k8s-app": "kube-dns"}, "stonekey-system/git-server": name("git-server"), "cert-manager/cert-manager": name("cert-manager"),
    "argocd/controller": name("argocd-application-controller"), "argocd/server": name("argocd-server"), "argocd/applicationsets": name("argocd-applicationset-controller"),
    "crossplane-system/provider-vault": {"pkg.crossplane.io/provider": "provider-vault"}, "crossplane-system/provider-aws": {"pkg.crossplane.io/provider": "provider-aws-s3"},
    "default/other": {}, "telemetry/other": {}, "openbao/other": {}})
def matches(selector, labels):
    for e in selector.get("matchExpressions", []):
        assert e["operator"] == "Exists", e
        if e["key"] not in labels: return False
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
if sys.argv[1] == "unlisted":  # programs that only the rule that closes everything is about
    for pod in ours:
        if not any(r["spec"]["podSelector"] and r["metadata"]["namespace"] == pod.split("/")[0] and matches(r["spec"]["podSelector"], pods[pod]) for r in rules): print(pod)
elif sys.argv[1] == "open":  # namespaces with a program and no rule that closes both ways for all
    closed = {r["metadata"]["namespace"] for r in rules if r["spec"]["podSelector"] == {} and set(r["spec"]["policyTypes"]) == {"Ingress", "Egress"} and not r["spec"].get("ingress") and not r["spec"].get("egress")}
    print(*sorted({p.split("/")[0] for p in ours} - closed))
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
telemetry/hub-metrics crossplane-system/provider-aws 8080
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
crossplane-system/provider-aws openbao/openbao 8200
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

@test "network: each of these namespaces is closed, and each program in them has its own list" {
  [ "$(python3 "$JUDGE" open)" = "" ]
  [ "$(python3 "$JUDGE" unlisted)" = "" ]
}
