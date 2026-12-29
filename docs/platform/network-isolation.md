# Spec: network isolation

Status: **partly built**. On KIND: steps 1 and 2, and connections for claims. No real cluster has been tried.

## Goal
Nothing is open unless it is listed: not another tenant, not an address on the internet. The same on every cluster.

## Today
A tenant's pods reach each other and DNS, and are reached through the gateway. Everything else is closed, both ways.

**Claims connect by themselves.** A service that claims a bucket lists nothing. The renderer opens the storage that
cluster uses, over its one port, for that service, and it closes when the claim goes.
- **It opens the storage service, not one bucket.** Buckets share addresses. What a service may do there is up to its
  cloud identity (bucket access).
- **Self-hosted sites:** the inventory has no storage address for them yet, so their buckets stay closed and the render
  says so.
- **Cloud sign-in without keys** isn't built. On GKE a pod asks the metadata address for its identity, and that is closed.
  It has to open for services with a claim, after checking what else it gives away.

## Proposal
**Step 1: plain Kubernetes `NetworkPolicy`.** The renderer writes it into each tenant's namespace, next to the
Namespace itself, and tenants can't change it (their Argo CD project already refuses it).
- **In:** only from the tenant's own namespace, the gateway, the platform's collectors, and tenants it lists.
- **Out:** only to its own namespace, DNS, the collector, tenants it lists, and IP ranges it lists.

It is enforced by GKE
([Dataplane V2](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/dataplane-v2)), and by the local KIND
clusters, where the cluster test tries it. EKS and RKE2 have to be checked when they are used.

### What a tenant writes
In its `values.yaml`, next to the rest of its settings:

```yaml
network:
  allowFrom: [acme/orders]        # tenants that may call me
  allowTo:
    tenants: [acme/payments]      # tenants I call
    ranges: [{ cidr: 203.0.113.0/24, port: 5432 }]   # public IPv4 addresses I call, over TCP
    hosts: [api.stripe.com]       # internet addresses I call by name, over HTTPS
```

- **Both tenants must agree.** A connection opens only when one lists `allowTo` and the other `allowFrom`. Nobody can open
  a way into someone else's service.
- **Claims are not listed here.** The platform connects a service to what it claims (above).
- **No private ranges.** They could be the platform's own addresses, or the cloud's metadata.
- **A name never opens a private address.** Whoever runs a name can point it anywhere, so private addresses stay closed
  for a service that lists names.
- **Exact names only,** no `*`. An empty or missing list means closed.

**Step 2: [Cilium](https://cilium.io/) as the network of every cluster.** Not only for rules. It gives us, the same way
everywhere:

| | What for |
| --- | --- |
| Rules by name | `hosts` above. Plain Kubernetes rules know only IP addresses |
| Rules per request | "May read, may not write", for HTTP |
| A live map of traffic (Hubble) | Which service talks to which, and what was refused. In the browser with `make traffic-map CLUSTER=<c>`, for platform admins |
| Encryption between nodes (WireGuard) | Traffic inside the cluster, without a mesh |
| [Tetragon](runtime-security.md) | The same project, for what happens inside containers |

Our own Cilium, or the cloud's network?

| | Our own Cilium everywhere | Each cloud's own network |
| --- | --- | --- |
| Rules | One kind | Three kinds |
| Features | All of the above, everywhere | GKE: names and Hubble, but [no rules per request](https://docs.cloud.google.com/kubernetes-engine/docs/how-to/configure-cilium-network-policy), and names can't be combined with encryption. EKS: names only on nodes AWS manages |
| Who fixes and updates it | We do | The cloud |
| Rules out | GKE Autopilot and Dataplane V2, EKS Auto Mode | Nothing |

Cilium documents running it on [GKE and EKS](https://docs.cilium.io/en/stable/installation/k8s-install-helm/). AWS
[supports only its own network](https://docs.aws.amazon.com/eks/latest/userguide/alternate-cni-plugins.html), so help comes
from Cilium's side. The same has to be expected of Google.

- **The network is chosen when a cluster is created,** and is hard to change later. So Cilium has to be tried on a real
  GKE cluster before the first one that matters.
- **Limit:** rules by name allow the addresses behind a name. When two sites share an address, as behind a large CDN,
  allowing one allows the other.

**Step 3: proof of which service is calling.** Rules go by namespace and labels, which the platform controls. A signed
identity per service is stronger. Cilium's first version of it is
[being removed](https://docs.cilium.io/en/stable/network/servicemesh/mutual-authentication/mutual-authentication/). The
[ztunnel replacement](https://docs.cilium.io/en/stable/security/network/encryption/) is in beta, and we follow that one
instead of adding a mesh. Before using it, check that it proves identity as well as encrypting, and how far it is. If a
customer needs this sooner, [Istio ambient](https://istio.io/latest/docs/ambient/overview/) has it today.

## Other networks considered
- **Calico** can sit on top of a cloud's own network, so there is less to run. But we found
  [rules by name](https://docs.tigera.io/calico-enterprise/latest/network-policy/domain-based-policy) only in its paid
  versions, and its [encryption](https://docs.tigera.io/calico/latest/network-policy/encrypt-cluster-pod-traffic) doesn't
  support GKE.
- **Antrea** has rules by name, but its rules per request are [still alpha](https://github.com/antrea-io/antrea/blob/main/docs/feature-gates.md),
  and it is a much smaller project.

## Decided
- **Step 1 now, with plain Kubernetes rules:** simple, and tied to no provider.
- **Closed by default, in both directions.** Tenants reach each other only when both list it.
- **Every internet address must be listed.**
- **No proxy of our own.**
- **Our own Cilium on every cluster,** for more than rules: also the traffic map, encryption and Tetragon.
- **No separate mesh.** We wait for Cilium's own, although it is in beta.
- **Connections that aren't HTTPS,** such as a database elsewhere, are listed by IP range and port, as a plain Kubernetes
  rule. A range that covers the platform or the metadata address is refused.
- **A new address needs no approval from the platform.** It is reviewed in the tenant's repository.
- **Traffic inside a cluster should end up encrypted.** Step 3 gets its own spec before it is built.

## Done when
In the cluster test, the throwaway tenant can't reach the example service's pods, the metadata address or an unlisted
internet address. With only one side listing the other it still can't; with both it can. A listed address works.
Step 1 is tried with an IP range, step 2 with a name.
A service reaches a bucket it claims without listing anything, and a service without that claim can't.
