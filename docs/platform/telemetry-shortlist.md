# Shortlist: better telemetry

Status: **agreed on 30 December 2026,** and being built. We read about these projects that day and tried none of them.
[Agents](observability.md#agents) are separate.

**Six things are worth doing, and none needs a new program.** We collect most of what we need, but don't ask it the right questions. The new
programs we looked at cost memory, or need more than the one day of data we keep.

## What is missing today

| For | The gap |
| --- | --- |
| **A tenant, at night** | No alert when a service is slow, or is stopped for using too much memory. Only when it fails, is down or keeps restarting |
| | Nothing says how reliable a service should be, so nobody can tell a bad day from a normal one |
| | Logs, traces and metrics are three separate screens. Nothing leads from a log line to its trace |
| | Nothing tells a team what its app should send, so it may have no traces at all |
| **The platform team** | Lost telemetry goes unnoticed. The stores and collectors count what they drop, but we don't collect those counts |
| | Every check looks from inside. A service with healthy pods that nobody can reach raises no alert |
| **An auditor** | We record who changed a cluster by hand or went into a pod, but [nobody is told](audit.md#today) |
| | Records are gone after a day. That is already on the [roadmap](roadmap.md), and matters more than anything here |

## Worth doing, in this order

**1. Two more alerts for every tenant: slow, and out of memory.**
- **Gives:** a tenant hears that a service is slow before its users complain, and why it was stopped. "Slow" uses the response times [Envoy](https://www.envoyproxy.io/docs/envoy/latest/configuration/upstream/cluster_manager/cluster_stats)
  already sends us. "Out of memory" uses why a container last stopped, which
  [kube-state-metrics](https://github.com/kubernetes/kube-state-metrics/blob/v2.21.0/docs/metrics/workload/pod-metrics.md) knows.
- **Costs:** no new part and no new data. Each rule runs once a minute in every workspace.
- **First step:** the out-of-memory alert, as it needs no limit to be agreed.

**2. Links between logs and traces in Grafana.**
- **Gives:** one click from a log line to its trace, and from a trace to its logs. Both are settings of the data sources:
  [from logs](https://grafana.com/docs/grafana/latest/datasources/loki/configure/) and
  [from traces](https://grafana.com/docs/grafana/latest/datasources/tempo/configure-tempo-data-source/configure-trace-to-logs/).
- **Costs:** no memory on the hub. It only helps apps that send traces and put the trace's ID in their logs.
- **First step:** both links, and half a page in the tenant guide on what to send, under
  [OpenTelemetry's own names](https://opentelemetry.io/docs/specs/semconv/http/http-metrics/).

**3. An alert when a person changes production by hand, or goes into a pod.**
- **Gives:** the other half of the audit trail: somebody looks. Grafana can [alert on logs](https://grafana.com/docs/grafana/latest/datasources/loki/alerting/).
- **Costs:** no new part. Our short alert files only ask Mimir today, so they need a way to ask the audit logs. On a laptop everyone has the
  same name, so there it can't say who.
- **First step:** going into a pod, as that is rare and never routine.

**4. Notice when telemetry is lost.**
- **Gives:** trust in the rest. By default Mimir takes [150,000 series per tenant](https://grafana.com/docs/mimir/latest/configure/configuration-parameters/)
  and drops what is over. The tenant sees a gap and no reason. A lost audit record is worse. Collectors count
  [what they couldn't send](https://opentelemetry.io/docs/collector/internal-telemetry/).
- **Costs:** a few more numbers per store and node.
- **First step:** add the stores' counts of dropped data to the list the hub already reads, and one alert for the platform team.

**5. Call services from outside their cluster.**
- **Gives:** an alert when the way in is broken: gateway, route, network or, later, a certificate about to expire.
- **Costs:** the collector we run on the hub has [a check for this](https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/v0.167.0/receiver/httpcheckreceiver).
  It is marked alpha, and one person looks after it. If it disappoints, [blackbox exporter](https://github.com/prometheus/blackbox_exporter) does the same as one more pod.
- **First step:** one address per cluster, the example service's, called from the hub once a minute.

**6. A target for every service: how many requests should succeed, and how many should be fast.**
- **Gives:** a team sees how much of its room for failure is used up, and hears when it is gone. Also called service level objectives.
- **Costs:** no new part, and not Pyrra or Sloth: rules and a dashboard over the Envoy numbers we have. A target counts over the one day we keep, so it
  forgets yesterday, and a quiet service can miss it through a few failed requests.
- **First step:** one baseline for every service. Having it is what makes it easy to adjust.

**Who is behind them.** 1 to 4 and 6 are mostly settings in [Grafana](https://github.com/grafana/grafana) (AGPL 3.0, by Grafana Labs, not in the CNCF, last release 22 December 2026, the one we run).
4 and 5 use the [OpenTelemetry collector](https://github.com/open-telemetry/opentelemetry-collector-contrib) (Apache 2.0,
[graduated](https://www.cncf.io/projects/) in the CNCF, last release 10 December 2026, the one we run). Memory is expected to stay about
the same, but that isn't measured.

## Looked at and turned down

| | Licence, CNCF, last release | Why not |
| --- | --- | --- |
| [Pyrra](https://github.com/prometheus-community/pyrra), service level objectives | Apache 2.0, not in it, September 2026 | Made to count over weeks, and we keep a day. Two more pods for what rules in Grafana can do (6) |
| [Sloth](https://github.com/slok/sloth), the same | Apache 2.0, not in it, April 2026 | Counts over 28 or 30 days unless changed, and writes rules for Prometheus, not for Grafana |
| [OpenCost](https://github.com/opencost/opencost), cost per tenant | Apache 2.0, incubating, December 2026 | Needs prices, and a laptop has none. Asks for 55 MB each for two containers, and may use 1 GB each. **Look again with the first real cloud** |
| [Pyroscope](https://github.com/grafana/pyroscope), profiling | AGPL 3.0, not in it, December 2026 | A fourth store, and apps must change or we need eBPF, which is settled. Memory: we don't know |
| [kubernetes-mixin](https://github.com/kubernetes-sigs/kubernetes-mixin), ready-made dashboards and alerts | Apache 2.0, a Kubernetes project, December 2026 | Some of it expects numbers we don't collect, such as slowed-down CPU. A good list to borrow single alerts from |
| [argo-cd-mixin](https://github.com/adinhodovic/argo-cd-mixin) | Apache 2.0, not in it, no releases | One person's project, and we have Argo CD's own dashboard |
| [Grafana's Drilldown apps](https://github.com/grafana/logs-drilldown), search without a query language | AGPL 3.0, not in it, December 2026 | The best of the rest. Grafana would download them at every start, and Loki needs [another part turned on](https://grafana.com/docs/grafana/latest/explore/simplified-exploration/logs/access/). After the links |
| [Exemplars](https://grafana.com/docs/mimir/latest/configure/configuration-parameters/), from a graph to one trace | Part of Mimir | Experimental, off by default, and only for apps that send them |
| [Traces from the gateway](https://gateway.envoyproxy.io/docs/tasks/observability/proxy-trace/) | Part of Envoy Gateway | They would be stored as the platform's, so tenants wouldn't see them without more work |
| [Service maps from Tempo](https://grafana.com/docs/tempo/latest/metrics-from-traces/metrics-generator/) | Part of Tempo | Another part, which reads from Kafka |
| [mimirtool](https://grafana.com/docs/mimir/latest/manage/tools/mimirtool/), finds unused metrics | Part of Mimir | Mimir uses about 90 MB. Run it once, by hand, if that grows |
| [Perses](https://github.com/perses/perses), dashboards as code | Apache 2.0, [sandbox](https://landscape.cncf.io/), December 2026 | Ours are in git already |
| [Weaver](https://github.com/open-telemetry/weaver), checks names of metrics | Apache 2.0, part of OpenTelemetry, December 2026 | Too much for a handful of services |

## Decided
- **A service is slow** when the slowest 5% of its requests take over a second, for 10 minutes. Tenants can tune it later.
- **The collector's web check may be used,** although it is alpha.
- **Changes made by hand** are told to the platform team only.
- **Targets come now, not later,** with a baseline over one day. We tune it once we see real numbers, and when metrics are kept for longer.
- **The platform team also hears when one of its own deploys is stuck.** Today only tenants do, about theirs.
