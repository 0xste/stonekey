#!/usr/bin/env python3
"""Generate the global edge's Envoy config from the inventory and region registry.

    yq -o=json platform/inventory/clusters.yaml > c.json; yq -o=json platform/inventory/regions.yaml > r.json
    edge-config.py c.json r.json [workers [nodes]] > envoy.json

nodes = a file with the machines that run, "<cluster> <machine>" a line. A cluster that isn't in it gets the names kind
would give: <cluster>-control-plane, <cluster>-worker, <cluster>-worker2, ... for this many workers (local/kind/workload.yaml,
default 2). Every node of a cluster is an endpoint at the same priority, since the Gateway's NodePort answers on all of them. A region is down when none of them answer.

The edge stands in for Route 53 / Global Accelerator locally:
  <svc>.<ns>.<region>.<domain>  -> that region's cluster only (individually addressable)
  <svc>.<ns>.global.<domain>    -> strict by geography: the region owning the client's continent
                                   (header x-client-geo, e.g. EU / NA; GeoIP stand-in), and the next
                                   region in its failover list only when that region is unhealthy
                                   (Envoy priority failover with active health checks).
Region health = the platform /healthz route on each cluster's Gateway (platform/workload/gateway).
"""
import json
import sys

NODE_PORT = 30080
LISTEN = 8088

clusters_doc = json.load(open(sys.argv[1]))
regions_doc = json.load(open(sys.argv[2]))
WORKERS = int(sys.argv[3]) if len(sys.argv) > 3 else 2
RUNNING = {}
for line in open(sys.argv[4]) if len(sys.argv) > 4 else []:
    RUNNING.setdefault(line.split()[0], []).append(line.split()[1])
# Regions are logical (us-east, eu-central, ...): continents and failover order per region.
geo = regions_doc.get("regions", {})
default_region = regions_doc.get("default")

# kind workload clusters only: the hub (role: mgmt) serves no tenant traffic.
kind = [c for c in clusters_doc["clusters"]
        if c["provider"] == "kind" and c.get("role", "workload") == "workload"]
by_env = {}
for c in kind:
    by_env.setdefault(c["env"], {})[c["region"]] = c["cluster"]


def nodes(cluster):
    return RUNNING.get(cluster) or [f"{cluster}-control-plane"] + [f"{cluster}-worker{i if i > 1 else ''}" for i in range(1, WORKERS + 1)]


def endpoint(cluster, priority):
    return {
        "priority": priority,
        "lb_endpoints": [{"endpoint": {"address": {"socket_address": {
            "address": n, "port_value": NODE_PORT}}}} for n in nodes(cluster)],
    }


def envoy_cluster(name, ordered_clusters):
    return {
        "name": name,
        "type": "STRICT_DNS",
        "connect_timeout": "1s",
        "dns_lookup_family": "V4_ONLY",
        "load_assignment": {"cluster_name": name, "endpoints": [
            endpoint(c, i) for i, c in enumerate(ordered_clusters)]},
        "health_checks": [{
            "timeout": "1s", "interval": "2s", "unhealthy_threshold": 2, "healthy_threshold": 1,
            "no_traffic_interval": "2s",
            "http_health_check": {"host": "health.stonekey.localhost", "path": "/healthz"},
        }],
        # Service-level failures (5xx) also eject a region's endpoint for a while.
        "outlier_detection": {"consecutive_5xx": 3, "interval": "2s", "base_ejection_time": "10s"},
        # Fail over only when the primary is down, not when it's partly degraded.
        "common_lb_config": {"healthy_panic_threshold": {"value": 0}},
    }


def route(cluster, name, match_headers=None):
    m = {"prefix": "/"}
    if match_headers:
        m["headers"] = match_headers
    return {
        "match": m,
        "route": {"cluster": cluster, "timeout": "15s",
                  "retry_policy": {"retry_on": "connect-failure,refused-stream,unavailable",
                                   "num_retries": 1}},
        # The address that connected, over whatever the caller wrote there (without DIRECT, Envoy believes its X-Forwarded-For). The cluster's gateway counts requests by it (platform/workload/gateway).
        "request_headers_to_add": [{"header": {"key": "x-caller-address", "value": "%DOWNSTREAM_DIRECT_REMOTE_ADDRESS_WITHOUT_PORT%"},
                                    "append_action": "OVERWRITE_IF_EXISTS_OR_ADD"}],
        "response_headers_to_add": [{"header": {"key": "x-stonekey-edge-route", "value": name},
                                     "append_action": "OVERWRITE_IF_EXISTS_OR_ADD"}],
    }


envoy_clusters, vhosts = [], []
for env, region_map in sorted(by_env.items()):
    domain = regions_doc["environments"][env]["domain"]["kind"]
    env_regions = [r for r in regions_doc["environments"][env]["regions"] if r in region_map]

    for region in env_regions:
        name = f"{env}-{region}"
        envoy_clusters.append(envoy_cluster(name, [region_map[region]]))
        vhosts.append({"name": name, "domains": [f"*.{region}.{domain}"],
                       "routes": [route(name, f"regional/{region}")]})

    def global_cluster(owner):
        order = [owner] + [r for r in geo.get(owner, {}).get("failover", []) if r in env_regions and r != owner]
        order += [r for r in env_regions if r not in order]
        return f"{env}-global-{owner}", [region_map[r] for r in order]

    routes = []
    for owner in env_regions:
        name, order = global_cluster(owner)
        envoy_clusters.append(envoy_cluster(name, order))
        for continent in geo.get(owner, {}).get("continents", []):
            routes.append(route(name, f"global/{owner}/{continent}",
                                [{"name": "x-client-geo", "string_match": {"exact": continent}}]))
    fallback = default_region if default_region in env_regions else env_regions[0]
    routes.append(route(f"{env}-global-{fallback}", f"global/{fallback}/default"))
    vhosts.append({"name": f"{env}-global", "domains": [f"*.global.{domain}"],
                   "routes": routes})

config = {
    "admin": {"address": {"socket_address": {"address": "0.0.0.0", "port_value": 9901}}},
    "static_resources": {
        "listeners": [{
            "name": "edge",
            "address": {"socket_address": {"address": "0.0.0.0", "port_value": LISTEN}},
            "filter_chains": [{"filters": [{
                "name": "envoy.filters.network.http_connection_manager",
                "typed_config": {
                    "@type": "type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager",
                    "stat_prefix": "edge",
                    # Clients send Host: <name>:8088. Envoy domains can't mix a suffix wildcard with
                    # a port wildcard, so drop the port before virtual host matching.
                    "strip_any_host_port": True,
                    "route_config": {"name": "edge", "virtual_hosts": vhosts},
                    "http_filters": [{"name": "envoy.filters.http.router", "typed_config": {
                        "@type": "type.googleapis.com/envoy.extensions.filters.http.router.v3.Router"}}],
                },
            }]}],
        }],
        "clusters": envoy_clusters,
    },
}
json.dump(config, sys.stdout, indent=1)
