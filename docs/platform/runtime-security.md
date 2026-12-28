# Spec: notice when a running container misbehaves

Status: **proposed**. Planned for later, together with Cilium. Alerts need observability first.

## Goal
If someone breaks into a running service, we find out within minutes, know what they ran, and can stop it.

## Where this fits

| Layer | Stops | Status |
| --- | --- | --- |
| Restricted pods, Argo CD limits per tenant | Privileged pods, reaching into another tenant | built |
| Trusted images, Kyverno | Unknown images, unsafe settings | specs |
| Network isolation | Moving on to another tenant | spec |
| Audit trail | Nothing; records who changed what in Kubernetes | spec |
| **Runtime security, this one** | A trusted image that is broken into **while it runs** | **missing** |
| **Cluster setup check, this one** | A node or cluster set up unsafely | **missing** |

## Proposal: watch what runs
**[Tetragon](https://tetragon.io/)** on every node of every cluster, as a platform add-on.

| | Tetragon | [Falco](https://falco.org/) | [KubeArmor](https://kubearmor.io/) |
| --- | --- | --- | --- |
| Licence | Apache 2.0 | Apache 2.0 | Apache 2.0 |
| Watches programs, files and connections | yes | yes | yes |
| Can block, not only report | yes, in the kernel | no, needs another tool to react | yes |
| Rules for one namespace or pod label | yes | through conditions in each rule | yes |
| Ready-made alert rules | few, we write ours | **many** | some |

Falco is the better choice if we only ever want alerts. Tetragon fits better if we want to block later, with one tool.
It works without Cilium as the network.

**Start with four rules,** because too many alerts get ignored:
1. A shell or package manager starts in a tenant's container.
2. A program runs that was written after the container started.
3. A container reads the node's own files or credentials.
4. A container connects to the cloud's metadata address.

**Report first, block later.** A rule may block only after it has run for a month without a false alarm. Killing a healthy
service by mistake is its own outage.

## Proposal: check the cluster's setup
[kube-bench](https://github.com/aquasecurity/kube-bench) once a week, against the CIS benchmark, a public checklist for
safe Kubernetes. It matters most for RKE2 on bare metal, where nobody else looks after the control plane.

## Costs and risks
- **Tetragon can see every process on a node.** That is why other eBPF tooling
  was dropped. Here it is the purpose, so only the platform team may change its rules, and its image is one we signed.
- **Command lines can contain passwords.** They are hidden before events leave the node.
- **Its pods need more rights than Kyverno allows,** so it needs a written exception.
- **Memory** is measured in the first PR, before it goes on anywhere by default.
- **On a laptop** all kind nodes share one kernel, so results there are less exact than on real nodes.
- **GKE Autopilot** [blocks such tools](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/about-autopilot-privileged-workloads)
  unless they are on an approved list. We plan normal GKE clusters. Still to be tested there.

## Decided
- **Later, together with [Cilium](https://cilium.io/),** when traffic between services gets encrypted. Tetragon doesn't
  need Cilium, so if we choose something else, or a provider brings its own network as GKE does, it still goes ahead.
- **Tetragon,** not Falco.
- **Report only at first.** A rule may block after a month without a false alarm.
- **Alerts go to the platform team.** Tenants see events from their own services in Grafana.
- **Off by default on laptops.** One command turns it on, and the cluster test uses it.

## Done when
In the cluster test, a shell started in the throwaway tenant's pod raises an alert with the tenant, pod and command, and
normal traffic to the example service raises none.
