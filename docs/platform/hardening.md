# Spec: hardening, after looking at it as an attacker

Status: **agreed.** The review was done on 30 December 2026, on the local hub and one cluster, reading only and with dry runs. Fixed since: A3, A7, A2 for tenants, [their setups](tenant-setups.md) and the page, but not for the platform's own add-ons, and A1 on the hub, except that Crossplane can still read every Secret, B1, B2 but for the image rules, B5, B6, B11 and C2.

## Goal
**No single mistake, stolen key or broken program is enough.** For each way in, at least two layers that don't depend on each other stand between it and other tenants, secrets or production.

## In short
**Tenants are well contained. The platform's own tools aren't.** The hub's programs have far more rights than they need, and whoever can push to `main` can change everything, including the rules that should stop them.

## What held

| Tried | Stopped by |
| --- | --- |
| Running as root, privileged, on the host's network | The chart or the cluster (Pod Security) |
| Another tenant's labels, hostname or registry | The chart |
| Opening the cloud's metadata address, private ranges or the whole internet | The renderer |
| A service name that writes outside its folder | The renderer |
| OpenBao, Grafana and Loki, from a program on the hub without rules | The hub's network rules |
| An unknown hostname, a path with `../` and huge headers at the gateway | The gateway |

## What didn't
**A** has to be fixed before a real hub, **B** before a real tenant, **C** after that.

### Least privilege

| | Found | What it means | Fix |
| --- | --- | --- | --- |
| **A1** | Each Crossplane plugin can read every Secret on the hub, and Crossplane is admin on every cluster | Breaking into one plugin is breaking into everything | [Its own spec](crossplane-rights.md) |
| **A2** | Argo CD is admin on the hub and every cluster. Its web page's own identity can read every Secret on the hub and start commands in pods, although that button is off | A hole in the page that people sign in to gives away the keys to all clusters | The page's identity only gets Argo CD's own namespace. On clusters, an identity for tenants' services that can only make what tenants may have |
| **A3** | Argo CD's `default` project allows anything, anywhere, from any repository | One wrong application is enough | A project for the platform with its own repositories and kinds. `default` allows nothing |
| **A4** | Cluster API's operator is admin on the hub | As A1 | Install its parts from git, without the operator, or limit it |

### Zero trust

| | Found | What it means | Fix |
| --- | --- | --- | --- |
| **A5** | `main` isn't protected: GitHub's free plan doesn't offer it for private repositories. What is on `main` decides the policies, whose signatures count, and what runs | One stolen token is all of production. Every other check can be changed by the same push | Protected `main`, and a second person for policies, trust and rights. Clusters only accept what the bot signed |
| **A6** | Platform admins are listed by GitHub user name. A name can be given up, and taken by somebody else | A stranger could become admin | Admins from a team in the organisation, which requires two-factor sign-in, or by GitHub's number for a person |
| **A7** | The made-up people, with their published password, stay next to GitHub sign-in. One of them is an admin. Argo CD's first password still exists too | Harmless on a laptop, and fatal on a real hub | Refuse to publish either to a hub that isn't local |
| **B1** ✅ | Most programs on the hub have no network rules. From Dex, the control plane, Argo CD and any internet address answer | Whoever gets into one can look around, and send data out | The [hub's network rules](hub-network.md). Still open: the four that may reach the internet reach any public address over HTTPS, as plain rules know no names |

### Defence in depth

| | Found | What it means | Fix |
| --- | --- | --- | --- |
| **B2** | Nothing checks what runs on the hub. There is no Kyverno, and only 2 of its 23 namespaces enforce the restricted Pod Security level | The most valuable cluster has the fewest checks | Pod Security on every namespace, exceptions by name, and the image rules there too |
| **B3** | The platform's own images run by tag, unchecked: 37 of them on the hub | A replaced image at one supplier runs as admin | [Our own signed copies](image-trust.md), by digest |
| **B4** | Kubernetes stores Secrets unencrypted on the local clusters. OpenBao's unlock key is one of them | A copy of the disk opens OpenBao | On a real hub, the cloud's key service for both |
| **B5** | Root and privileged pass our renderer, and only the cluster refuses them. The hostname is only checked by the chart. A cloud role on a service's account isn't checked at all | One layer where there should be two | The chart refuses the first two and the role. The cluster checks that a hostname belongs to its tenant |
| **B6** | No limits per tenant. 5,000 copies render without a word | One tenant can fill a cluster for all | A quota for each tenant, by environment |

## Public networking
What anyone on the internet could reach on a real cluster: the gateway, and nothing else ([decision 17](../decisions/0017-only-tenants-are-public.md)). The local one is plain HTTP and has no protection of its own.

| | Found | Fix |
| --- | --- | --- |
| **B7** | **No HTTPS,** and no design for it | Certificates made and renewed by themselves, TLS 1.2 or newer, and plain HTTP only redirects |
| **B8** | **No limits.** No policy for requests, connections, time or size. A small burst, 300 requests with 30 at once, was all let through | Limits per caller and per service at the gateway, with safe defaults that a team can lower. **Built, but without a limit on the size of a request:** the gateway would have to hold each one whole, which breaks WebSockets and long uploads |
| **B9** | **Nothing in front** against floods and common attacks | The cloud's own protection. The gateway then takes traffic from there only |
| **B10** | **All tenants share a parent domain.** A page can set cookies for its parent, so one tenant's service can disturb another's sign-in | A domain only for tenants, on the [Public Suffix List](https://publicsuffix.org/), so browsers keep them apart |
| **B11** ✅ | **Headers from strangers are believed.** Locally `x-client-geo` picks the region | The gateway removes such headers, and `X-Forwarded-For`, and sets its own |
| **C1** | **Names that stay behind.** If a name outlives its load balancer, somebody else can get that address | The name goes first, and a daily check looks for names that lead nowhere |
| **C2** ✅ | **Services say what they run,** such as `nginx/1.31.11` | Our nginx stops saying it. The gateway removes the header |

**Control planes are where a cloud's defaults work against us.** Amazon [gives a new EKS cluster a public one](https://docs.aws.amazon.com/eks/latest/userguide/cluster-endpoint.html), guarded by sign-in alone. On the first real cloud:

| | Rule | How we know |
| --- | --- | --- |
| **A8** | Every control plane is private from the moment it is made, not closed afterwards | The render refuses a cluster that doesn't say so, and a check from outside gets no answer |
| **A9** | GitHub never connects to a cluster. Argo CD fetches from git, so there is no deploy runner with a fixed address to protect | No workflow holds a cluster's login |
| **A10** | If a workflow ever needs the cloud, it signs in with GitHub's short-lived identity, for one repository and one environment that is for `main` only. Never a stored key | The role refuses another repository, branch or environment |
| **A11** | A way in for when the private network and the hub are both down, written down and [practised](recovery-drills.md) | Drill 4 |

**Still open for A8:** the laptop makes the first hub, so it has to reach a private control plane before there is a private network. Decide this with the AWS layout.

**The way out matters too.** A tenant's service reaches only listed addresses, but can still leak a little through DNS. Record DNS questions and raise an alert for odd ones, as blocking them all would break too much (**C3**).

## Who watches
Each refusal above is only useful if somebody hears of it. Alerts for: a refused call by a platform identity, a change to policies or trust, an admin signing in, and a hub program connecting to a new address (**C4**).

**The first two are built** ([alerts](alerts.md)), for what Kubernetes records. Still missing:
- **Refusals of Argo CD and Crossplane,** apart from Secrets. Their calls aren't recorded, and Kubernetes can't record only the refused ones.
- **An admin signing in.** Argo CD and Grafana write that to logs nobody collects, and no list says who is an admin.
- **A new address.** Nothing on the hub records connections. That needs Cilium or Tetragon there.

## In steps
1. **On the laptop, now:** A2, A3, A7, B2, B5, B6, and the first step of A1. No cloud needed.
2. **With GitHub:** A5 and A6. Protection needs a paid plan or a public repository.
3. **Before the first real hub:** A4 and B3.
4. **Together with the AWS layout:** the rest of A1, A8 to A11, B4, B7 to B11.
5. **After that:** C1 to C4, and somebody from outside tries to break in.

**Each finding gets a test that fails today,** so it can't come back quietly.

## Not looked at
Holes in the programs themselves, the pods that get a Kubernetes token without needing it, GitHub's build workflows beyond their rights, a real cloud's settings, and what people do. Whoever builds a thing is also bad at breaking it: step 4 is there for a
reason.

## Decided
- **All of A comes before a real hub, and all of B before a real tenant.** That is a rule.
- **Changes to policies, trust and rights need a second person,** once there is one. Until then, a day passes between approving and applying them, with an alert.
- **HTTPS and limits at the gateway are one design,** with the cloud's protection in front.
- **Tenants get a domain of their own.** It is cheap now, and hard to change once services are live.
- **Quotas are on by default.** A team asks for more in a pull request.
