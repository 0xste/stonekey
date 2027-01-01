# workload

Stonekey's workload chart: one hardened Helm chart for every service, on every target. A service
provides a small `values.yaml`; platform-owned target overlays in
[`platform/targets/`](../../platform/targets/) carry the per-platform differences.

Teams don't run `helm install`. The platform renderer (`platform/render/stonekey-render.sh`) layers the
target overlay, the service's base/env/region values and the platform identity, runs `helm template`,
and commits the output to the GitOps tree that Argo CD syncs. See
[`docs/platform/`](../../docs/platform/) for the full process.

## Quick start

```yaml
# .stonekey/<service>/values.yaml in a service repo (see tenant/example-service)
image:
  name: my-service
  tag: v1.2.3
httpRoute:
  enabled: true
```

Render it locally against a target:

```bash
helm template my-service charts/workload \
  -f platform/targets/eks.yaml \
  -f .stonekey/<service>/values.yaml
```

## Deployment targets

| Target | Environment | Registry | Identity | Replicas / PDB | Topology | Ingress | DNS |
|---|---|---|---|---|---|---|---|
| `eks` | Managed Kubernetes on AWS | `registry.example.com` (placeholder, e.g. ECR) | Pod Identity, from the claims | 2 / `maxUnavailable: 1` | Zone + node spread | Gateway API (HTTPRoute) | Regional + Route 53 geolocation records (`dns.geoProvider: aws`) |
| `gke` | Managed Kubernetes on Google Cloud | `registry.example.com` (placeholder, e.g. Artifact Registry) | Workload Identity, from the claims | 2 / `maxUnavailable: 1` | Zone + node spread | Gateway API on Envoy Gateway | Regional record only (`dns.geoProvider: none`); the platform owns global geo records |
| `rke2` | Self-hosted (e.g. RKE2), possibly air-gapped | `registry.example.local` (placeholder) | None (Secrets) | 2 / `maxUnavailable: 1` (single-node sites opt out per service) | Node spread (zones if labelled) | Gateway API on Envoy Gateway, MetalLB/kube-vip for the address | Off; global hostnames need a GSLB (e.g. k8gb) or an edge proxy |

The `local` target ([`platform/targets/local.yaml`](../../platform/targets/local.yaml)) is the laptop KIND harness (provider `kind`): no DNS, a plain-HTTP Gateway listener, public images and no OTel. It's a test harness, not a deployment target. Target overlays are tested in [`platform/targets/tests/`](../../platform/targets/tests/) (`make test-chart` runs them with the chart's own suites).

## Platform defaults

The chart renders a Deployment, Service, ServiceAccount and PodDisruptionBudget, plus an optional HorizontalPodAutoscaler and HTTPRoute. Rendering fails, with an error naming the key to fix, when:

- `replicaCount` (or `autoscaling.minReplicas`) is below 2. Single-node targets opt out with `availability.allowSingleReplica: true`.
- `resources.requests.cpu` or `resources.requests.memory` is missing.
- `workloadType` is not `deployment`. StatefulSet, Job and CronJob are not implemented yet.
- The PDB could never allow an eviction, or `lifecycle.preStopSleepSeconds` is not shorter than `terminationGracePeriodSeconds`.

Containers run as non-root (UID/GID 2000) with a read-only root filesystem, no privilege escalation, all capabilities dropped and the `RuntimeDefault` seccomp profile. `/tmp` is a writable `emptyDir`. List any other directories the process writes to in `writablePaths`. For example, nginx needs:

```yaml
writablePaths:
  - /var/cache/nginx
  - /var/run
```

Rollouts never drop below the desired replica count (`maxUnavailable: 0`, `maxSurge: 25%`). A startup probe gates liveness and readiness, and reuses the liveness handler unless you set one. A 5s `preStop` sleep gives load balancers time to stop routing to a pod before it receives SIGTERM.

## Placement and traffic

Services are **global** by default: the platform renderer (`platform/render/stonekey-render.sh` at the repo root) renders the chart once for every region of the environment. Opting out takes an explicit unlock:

```yaml
placement:
  regions: [eu-central]
  regionalUnlock: "EU data residency (TICKET-123)"
```

The renderer checks regions against its region registry. The chart enforces the unlock rule: rendering fails if `regions` isn't `[global]` and `regionalUnlock` is empty, or if `global` is mixed with explicit regions. Regions are **logical** names (`us-east`, `eu-central`, `eu-west`), the same on every provider; the renderer maps them to each provider's own region and passes that as `global.providerRegion` (label `stonekey.xyz/provider-region`). The renderer sets `global.env`, `global.region`, `global.providerRegion`, `global.regions`, `global.placementMode`, `global.regionalUnlock`, `global.domain` and `global.geo.*` as the last values layer, so tenants can't override them. These keys label every workload and pod with `stonekey.xyz/{env,region,placement}`.

When `httpRoute.enabled` is set and the platform provides `global.domain`, the HTTPRoute gets two hostnames. They are always derived, so a service can't take another's hostname:

- `<fullname>.<namespace>.<region>.<domain>`: this region only.
- `<fullname>.<namespace>.global.<domain>`: served by the region that owns the client's continent.

Every rule sets the response header `x-stonekey-region: <region>`, so clients and tests can see which region answered.

The service gets the caller's address in `X-Forwarded-For`: one address, set by the platform's gateway. What a caller writes there is dropped.

With `dns.enabled` (on in the eks and gke targets), the chart renders an external-dns `DNSEndpoint`. It contains a plain record for the regional hostname and, for the global hostname, one Route 53 geolocation record per continent the region owns (`aws/geolocation-continent-code`, `setIdentifier: <region>-<continent>`). The default region also gets a default record (`aws/geolocation-country-code: "*"`). `dns.healthCheckId` is attached to the global records. The health check must already exist, because external-dns doesn't create health checks. With `dns.geoProvider: none` (the gke target) only the regional record is rendered: Cloud DNS geolocation routing policies can't be expressed through a `DNSEndpoint`, so the platform owns the global hostname's records there.

> **Limitation:** Route 53 geolocation alone doesn't fail over to the *next region*. When a geolocation record's health check fails, Route 53 tries the larger enclosing geography and then the Default record ([AWS docs](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/resource-record-sets-values-geo.html#rrsets-values-geo-associate-with-health-check)). Unhealthy EU traffic therefore goes to the default region, not to `global.geo.failover[0]`. True per-geography failover needs nested records (a geolocation alias pointing at a failover pair) or a Route 53 traffic policy, which the platform owns.

## Infrastructure claims (CRDs)

Claims are platform-owned Kubernetes APIs for infrastructure. Teams declare what they need in their
namespace; the platform provisions it per target.

| Claim | Status | Spec |
|---|---|---|
| Bucket | Implemented (Crossplane v2) | [`claims/bucket/definition.yaml`](../../claims/bucket/definition.yaml) |
| Secret | Implemented (Crossplane v2, OpenBao) | [`claims/secret/definition.yaml`](../../claims/secret/definition.yaml) |

## Values

### Chart

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| chart.name | string | `"workload"` | Which of the approved charts this service uses: a folder in Stonekey's `charts/`. The platform reads it, not the chart. |
| chart.version | string | `""` | Its version, without the last number: `"0.2"` gets the newest `0.2.x` with every delivery. Empty: the newest of all. |

### Deployment Target

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| deploymentTarget | string | `""` | Deployment target. **Required.** Set via target file, not directly. One of: `eks`, `gke`, `rke2`, or `local` (the laptop KIND harness); see platform/targets/<target>.yaml. |

### Global

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| global.imageRegistry | string | `"registry.example.com"` | **Platform-set.** Container registry prepended to image references. Set per target. |
| global.env | string | `""` | **Platform-set** (last values layer, tenants can't override). Environment name, e.g. `production`. Sets the `stonekey.xyz/env` label. |
| global.region | string | `""` | **Platform-set.** Logical region this release is rendered for (`us-east`, `eu-central`, `eu-west`, ...), the same name on every provider. Sets the `stonekey.xyz/region` label, the regional hostname and the `x-stonekey-region` header. |
| global.providerRegion | string | `""` | **Platform-set.** The provider's own region behind `region`, e.g. `us-east-1` on EKS or `europe-west3` on GKE. Informational: sets the `stonekey.xyz/provider-region` label. |
| global.regions | list | `[]` | **Platform-set.** Final regions this service is placed in for the environment. |
| global.placementMode | string | `""` | **Platform-set.** `global` or `regional`, resolved from `placement`. Sets the `stonekey.xyz/placement` label. |
| global.regionalUnlock | string | `""` | **Platform-set.** The `placement.regionalUnlock` reason the platform accepted (audit trail). |
| global.domain | string | `""` | **Platform-set.** Environment DNS domain, e.g. `prod.stonekey.internal`. Empty means no HTTPRoute and no DNS records. |
| global.secrets | list | `[]` | **Platform-set.** The service's Secret claims. Each is mounted from memory at `/secrets/<name>/<KEY>`. |
| global.geo.continents | list | `[]` | **Platform-set.** Route 53 continent codes (`AF AN AS EU NA OC SA`) this region serves on the global hostname. |
| global.geo.default | bool | `false` | **Platform-set.** True for the region that serves every location no region owns (Route 53 default record). |
| global.geo.failover | list | `[]` | **Platform-set.** Intended failover order when this region is unhealthy. Informational for the chart: Route 53 geolocation can't express it (see DNS section); the platform implements it. |

### Placement

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| placement.providers | list | `[]` | Providers to run on. `["*"]` is all of them. Otherwise `kind` is always one. Set in base values only. The environments are the folders next to this file. |
| placement.regions | list | `["global"]` | Regions to deploy to. `[global]` (the default) means every region of the environment. Anything else is a regional deployment and needs `regionalUnlock`. Don't mix `global` with regions. Set in base or env values only. |
| placement.regionalUnlock | string | `""` | Reason for opting out of global placement (recorded for audit). Required when `regions` isn't `[global]`. |

### Workload Type

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| workloadType | string | `"deployment"` | Resource to create. Only `deployment` is implemented today; `statefulset`, `job` and `cronjob` are reserved and fail rendering with a clear error until they are implemented. |

### Metadata

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| nameOverride | string | `""` | Override the chart name component of resource names. |
| fullnameOverride | string | `""` | Override the full resource name (release + chart). |
| containerName | string | `""` | Override the container name. Defaults to `image.name`. |
| partOf | string | `""` | Value for `app.kubernetes.io/part-of` label. |
| team | string | `""` | Value for `app.kubernetes.io/team` label. |

### Container

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| image.repositoryBase | string | `"apps"` | Base path within the registry. Combined with `image.name` to form `<repositoryBase>/<name>`. |
| image.name | string | `""` | Service image name. **Required.** e.g. `my-service`. |
| image.tag | string | `""` | Image tag. **Required.** Also used for the `app.kubernetes.io/version` label. |
| image.digest | string | `""` | Image digest, `sha256:...`. When set, it decides which image runs, whatever the tag points to. |
| image.pullPolicy | string | `"IfNotPresent"` | Image pull policy. |
| command | list | `[]` | Container command override. |
| args | list | `[]` | Container args override. |
| resources | object | `{"limits":{"memory":"512Mi"},"requests":{"cpu":"500m","memory":"512Mi"}}` | Container resource requests and limits. `requests.cpu` and `requests.memory` are **required** (rendering fails without them). Set a memory limit; leave CPU unlimited to avoid CFS throttling. |
| securityContext | object | `{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]},"privileged":false,"readOnlyRootFilesystem":true,"runAsNonRoot":true}` | Container-level security context. The root filesystem is read-only; use `writablePaths` (or `extraVolumes` + `extraVolumeMounts`) for directories the process must write to. The UID/GID come from `podSecurityContext`. |
| ports | list | `[{"containerPort":8080,"name":"http","protocol":"TCP"}]` | Primary container ports. The port named `http` is the default Service target port. |
| writableTmp | bool | `true` | Mount a writable `emptyDir` at `/tmp`. Most runtimes need it with a read-only root filesystem. |
| writablePaths | list | `[]` | Extra directories to make writable, each backed by its own `emptyDir` (e.g. `["/var/cache/nginx", "/var/run"]`). Added on top of `/tmp`. |
| extraVolumes | list | `[]` | Extra pod volumes (raw Kubernetes `volumes` entries). |
| extraVolumeMounts | list | `[]` | Extra container volume mounts (raw Kubernetes `volumeMounts` entries). |

### Pod

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| replicaCount | int | `2` | Number of replicas. Must be >= 2 unless `availability.allowSingleReplica` is true. Ignored when `autoscaling.enabled` is true. |
| availability.allowSingleReplica | bool | `false` | Allow fewer than 2 replicas (or `autoscaling.minReplicas` < 2). Only for targets that legitimately run one pod, such as a single-node rke2 site. The PDB is skipped below 2 replicas. |
| revisionHistoryLimit | int | `3` | Number of old ReplicaSets kept for rollback. |
| strategy | object | `{"rollingUpdate":{"maxSurge":"25%","maxUnavailable":0},"type":"RollingUpdate"}` | Deployment update strategy. `maxUnavailable: 0` keeps full capacity during rollouts. |
| podSecurityContext | object | `{"fsGroup":2000,"runAsGroup":2000,"runAsNonRoot":true,"runAsUser":2000,"seccompProfile":{"type":"RuntimeDefault"}}` | Pod-level security context. |
| serviceAccount.create | bool | `true` | Create a ServiceAccount for the workload. The platform's renderer always does. |
| serviceAccount.name | string | `""` | ServiceAccount name. Defaults to the fullname when `create` is true, `default` otherwise. The platform's renderer always uses the service's own name. |
| serviceAccount.annotations | object | `{}` | ServiceAccount annotations. Never a cloud role: a service gets its access from its claims. |
| serviceAccount.automountServiceAccountToken | bool | `false` | Mount the ServiceAccount API token into pods. Enable only if the app calls the Kubernetes API. |
| imagePullSecrets | list | `[{"name":"regcred"}]` | Image pull secrets. Set per target. |
| terminationGracePeriodSeconds | int | `30` | Termination grace period in seconds. Must be greater than `lifecycle.preStopSleepSeconds`. |
| lifecycle.preStopSleepSeconds | int | `5` | Seconds the container sleeps in a `preStop` hook (native `sleep` action, no shell needed) so endpoints and load balancers stop routing before SIGTERM. `0` disables it. |
| lifecycle.override | object | `{}` | Full container `lifecycle` override. When set, replaces the generated preStop hook. |
| nodeSelector | object | `{}` | Node selector. |
| tolerations | list | `[]` | Tolerations. |
| affinity | object | `{}` | Affinity rules. |

### Environment

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| env | object | `{}` | Plain environment variables as key-value pairs. |
| envFrom | list | `[]` | envFrom sources, `configMapRef` only. Secrets are never environment variables: use a Secret claim. |

### Probes

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| probes.startup.enabled | bool | `true` | Enable startup probe. Liveness and readiness wait until it succeeds, so slow starters don't need long `initialDelaySeconds`. |
| probes.startup.httpGet | object | `nil` | Startup probe handler. Empty means "reuse the liveness probe handler". |
| probes.startup.periodSeconds | int | `5` | Seconds between startup checks. |
| probes.startup.failureThreshold | int | `30` | Startup checks allowed before the container is restarted (`periodSeconds` x this = max startup time). |
| probes.startup.timeoutSeconds | int | `5` | Startup probe timeout. |
| probes.liveness.enabled | bool | `true` | Enable liveness probe. |
| probes.liveness.httpGet | object | `{"path":"/livez","port":"http"}` | Liveness probe handler. |
| probes.liveness.initialDelaySeconds | int | `0` | Liveness initial delay. The startup probe already gates liveness. |
| probes.liveness.periodSeconds | int | `10` | Seconds between liveness checks. |
| probes.liveness.timeoutSeconds | int | `5` | Liveness probe timeout. |
| probes.liveness.failureThreshold | int | `3` | Liveness failures before restart. |
| probes.liveness.successThreshold | int | `1` | Liveness successes to be considered healthy. |
| probes.readiness.enabled | bool | `true` | Enable readiness probe. |
| probes.readiness.httpGet | object | `{"path":"/readyz","port":"http"}` | Readiness probe handler. |
| probes.readiness.initialDelaySeconds | int | `0` | Readiness initial delay. The startup probe already gates readiness. |
| probes.readiness.periodSeconds | int | `10` | Seconds between readiness checks. |
| probes.readiness.timeoutSeconds | int | `5` | Readiness probe timeout. |
| probes.readiness.failureThreshold | int | `3` | Readiness failures before the pod is removed from endpoints. |
| probes.readiness.successThreshold | int | `1` | Readiness successes to be considered ready. |

### Service

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| service.enabled | bool | `true` | Enable Service resource. Auto-disabled for job/cronjob. |
| service.type | string | `"ClusterIP"` | Service type: ClusterIP, NodePort, LoadBalancer, headless. |
| service.port | int | `8080` | Service port. |
| service.targetPort | string | `"http"` | Container port (name or number) the Service forwards to. |
| service.annotations | object | `{}` | Service annotations. |

### PDB

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| pdb.enabled | bool | `true` | Enable PodDisruptionBudget. Only rendered when the (minimum) replica count is >= 2. |
| pdb.maxUnavailable | int | `1` | Maximum unavailable pods during voluntary disruptions. Used unless `minAvailable` is set. `1` always lets a drain make progress, at any replica count and with an HPA. |
| pdb.minAvailable | string | `""` | Minimum available pods (absolute or percentage). Takes precedence over `maxUnavailable` when set. Beware: percentages round up, so `51%` of 2 pods blocks every eviction. |
| pdb.unhealthyPodEvictionPolicy | string | `"AlwaysAllow"` | Let drains evict pods that are not Ready, so a crash-looping pod can't block a node drain. |

### Autoscaling

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| autoscaling.enabled | bool | `false` | Create a HorizontalPodAutoscaler. When enabled, `replicaCount` is ignored. |
| autoscaling.minReplicas | int | `2` | Minimum replicas. Must be >= 2 unless `availability.allowSingleReplica` is true. |
| autoscaling.maxReplicas | int | `5` | Maximum replicas. |
| autoscaling.targetCPUUtilizationPercentage | int | `80` | Target average CPU utilization (% of request). `0` disables the CPU metric. |
| autoscaling.targetMemoryUtilizationPercentage | int | `0` | Target average memory utilization (% of request). `0` disables the memory metric. |

### Topology

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| topologySpreadConstraints | list | `[{"maxSkew":1,"topologyKey":"topology.kubernetes.io/zone","whenUnsatisfiable":"ScheduleAnyway"},{"maxSkew":1,"minDomains":2,"topologyKey":"kubernetes.io/hostname","whenUnsatisfiable":"DoNotSchedule"}]` | Topology spread constraints. Any field of a Kubernetes `topologySpreadConstraint` is accepted. `labelSelector` defaults to the pod selector labels and `matchLabelKeys` to `[pod-template-hash]` (spread only the current rollout). By default copies need two machines at least, or the second one waits, and prefer different zones. Production refuses anything less. Set per target, for clusters with one machine. |

### Observability

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| otel.enabled | bool | `true` | Enable OTel environment variable injection. |
| otel.envVars | bool | `true` | Inject OTEL_* env vars into the container. |
| otel.endpoint | string | `"http://$(HOST_IP):4317"` | OTel collector endpoint. |
| otel.protocol | string | `"grpc"` | OTel exporter protocol. |
| otel.serviceName | string | `""` | Override OTEL_SERVICE_NAME. Defaults to fullname. |
| otel.traces.exporter | string | `"otlp"` | OTEL_TRACES_EXPORTER. |
| otel.traces.sampleRatio | string | `"1.0"` | Trace sample ratio. |
| otel.metrics.exporter | string | `"otlp"` | OTEL_METRICS_EXPORTER. |
| otel.logs.exporter | string | `"none"` | OTEL_LOGS_EXPORTER. |

### HTTPRoute

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| httpRoute.enabled | bool | `false` | Enable HTTPRoute resource. Rendered only when `parentRefs` is non-empty. |
| httpRoute.parentRefs | list | `[{"group":"gateway.networking.k8s.io","kind":"Gateway","name":"stonekey","namespace":"stonekey-gateway","sectionName":"https"}]` | Gateway parentRefs. Default: the platform Gateway every target runs (Envoy Gateway, `stonekey-gateway/stonekey`, HTTPS listener). The local target overrides the listener. |
| httpRoute.rules | list | `[]` | HTTPRoute rules (matches, filters, backendRefs). Empty means one rule sending all traffic to the Service. |
| httpRoute.limits.perCaller | string | `nil` | Requests a second from one address, for each of the gateway's two copies. The platform's own is 50, and this can only be lower. |
| httpRoute.limits.perService | string | `nil` | The same from all callers together. The platform's own is 500, and this can only be lower. |

### Network

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| network.allowFrom | list | `[]` | Tenants (`<org>/<repo>`) that may call this service. They must list this one in `allowTo.tenants` too. |
| network.allowTo.tenants | list | `[]` | Tenants (`<org>/<repo>`) this service may call. They must list this one in `allowFrom` too. |
| network.allowTo.hosts | list | `[]` | Internet names this service may call over HTTPS (port 443). Exact names, no `*`. |
| network.allowTo.ranges | list | `[]` | Public IPv4 ranges this service may call, each with one TCP port: `{ cidr: 203.0.113.0/24, port: 5432 }`. |

### DNS

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| dns.enabled | bool | `false` | Render an external-dns `DNSEndpoint` for the regional and global hostnames. Set per target. |
| dns.target | string | `""` | Record target, e.g. the regional ingress load balancer hostname. Set per target. Required when DNS records are rendered. |
| dns.recordType | string | `"CNAME"` | Record type for all records (`CNAME` for a hostname target, `A` for an IP). |
| dns.geoProvider | string | `"aws"` | Which geo routing records the global hostname gets. `aws`: Route 53 geolocation records via external-dns (`aws/geolocation-*`). `none`: only the regional record; the platform owns the global hostname (e.g. Cloud DNS routing policies on GKE, a GSLB on self-hosted sites). |
| dns.ttl | int | `60` | Record TTL in seconds. Keep it at 60 or less when using health checks. |
| dns.healthCheckId | string | `""` | Route 53 health check ID (must already exist; external-dns doesn't create it) attached to this region's global geolocation records, so Route 53 stops answering with an unhealthy region. |

### Other Values

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| global | object | `{"domain":"","env":"","geo":{"continents":[],"default":false,"failover":[]},"imageRegistry":"registry.example.com","placementMode":"","providerRegion":"","region":"","regionalUnlock":"","regions":[],"secrets":[]}` | ------------------------------------------------------------------------- |
| placement | object | `{"providers":[],"regionalUnlock":"","regions":["global"]}` | ------------------------------------------------------------------------- The platform renderer resolves placement against its region registry (unknown regions fail the whole render) and renders the chart once per placed cluster. The chart enforces the unlock rule. |
| image | object | `{"digest":"","name":"","pullPolicy":"IfNotPresent","repositoryBase":"apps","tag":""}` | ------------------------------------------------------------------------- |
| probes | object | `{"liveness":{"enabled":true,"failureThreshold":3,"httpGet":{"path":"/livez","port":"http"},"initialDelaySeconds":0,"periodSeconds":10,"successThreshold":1,"timeoutSeconds":5},"readiness":{"enabled":true,"failureThreshold":3,"httpGet":{"path":"/readyz","port":"http"},"initialDelaySeconds":0,"periodSeconds":10,"successThreshold":1,"timeoutSeconds":5},"startup":{"enabled":true,"failureThreshold":30,"httpGet":null,"periodSeconds":5,"timeoutSeconds":5}}` | ------------------------------------------------------------------------- Each probe is rendered as-is apart from `enabled`. To switch handler type, null the default one, e.g. `probes.liveness.httpGet: null` plus `probes.liveness.tcpSocket: {port: http}`. |
| service | object | `{"annotations":{},"enabled":true,"port":8080,"targetPort":"http","type":"ClusterIP"}` | ------------------------------------------------------------------------- |
| pdb | object | `{"enabled":true,"maxUnavailable":1,"minAvailable":"","unhealthyPodEvictionPolicy":"AlwaysAllow"}` | ------------------------------------------------------------------------- |
| autoscaling | object | `{"enabled":false,"maxReplicas":5,"minReplicas":2,"targetCPUUtilizationPercentage":80,"targetMemoryUtilizationPercentage":0}` | ------------------------------------------------------------------------- |
| otel | object | `{"enabled":true,"endpoint":"http://$(HOST_IP):4317","envVars":true,"logs":{"exporter":"none"},"metrics":{"exporter":"otlp"},"protocol":"grpc","serviceName":"","traces":{"exporter":"otlp","sampleRatio":"1.0"}}` | ------------------------------------------------------------------------- |
| httpRoute | object | `{"enabled":false,"limits":{"perCaller":null,"perService":null},"parentRefs":[{"group":"gateway.networking.k8s.io","kind":"Gateway","name":"stonekey","namespace":"stonekey-gateway","sectionName":"https"}],"rules":[]}` | ------------------------------------------------------------------------- |
| network | object | `{"allowFrom":[],"allowTo":{"hosts":[],"ranges":[],"tenants":[]}}` | ------------------------------------------------------------------------- Everything outside the repository's own namespace is closed unless it is listed here. The chart renders nothing from this: the platform writes the rules (docs/platform/network-isolation.md). |
| dns | object | `{"enabled":false,"geoProvider":"aws","healthCheckId":"","recordType":"CNAME","target":"","ttl":60}` | ------------------------------------------------------------------------- Rendered when dns.enabled, httpRoute is rendered and global.domain is set:   - <regional hostname>  plain record -> dns.target   - <global hostname>    one Route 53 geolocation record per global.geo.continents entry,                          plus a default ("*") record when global.geo.default is true Limitation: Route 53 geolocation alone does not fail over to the *next region*. When a geolocation record's health check fails, Route 53 falls back to the larger enclosing geography and then to the Default record, so EU clients would land on the default region, not on global.geo.failover[0]. True per-geography failover needs nested failover records (geolocation -> failover alias) or a Route 53 traffic policy, owned by the platform. |
