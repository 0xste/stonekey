# 9. One OpenBao per hub, and secrets only in memory

Status: accepted.

## Context
Bare metal has no secret store of its own, and someone who breaks into one cluster must not get every tenant's secrets.

## Decision
One OpenBao on each hub. Claiming a secret is what gives a service the right to read it, on the clusters where it is claimed. Its pods get
the values as files in memory.

## Not chosen
- **Each cloud's secret store:** a different one per provider, and none on bare metal.
- **Copies as Kubernetes Secrets, or environment variables:** easy to read or log by accident.
- **One OpenBao per cluster:** more to unlock, patch and back up.

## Consequences
- While a hub is down, a new pod that needs a secret can't start. Running pods carry on.
- Applications have to read files, and read them again to see a new value. Nothing restarts them.
- The Crossplane provider we use is made for Vault, so check it when either one is upgraded.

Details: [Secrets](../platform/secrets.md)
