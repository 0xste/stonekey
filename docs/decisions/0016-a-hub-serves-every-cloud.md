# 16. A hub serves every cloud, and can move to another

Status: partly replaced by [decision 20](0020-a-hub-lives-with-its-provider.md): a hub stays with its provider. That it can move still stands.

## Context
We have [two hubs](0002-two-hubs-no-standby.md) and expect clusters on more than one cloud. Something has to decide which hub looks after which
cluster, and what happens if the cloud a hub runs in is gone.

## Decision
Still two hubs in total, each serving clusters on any cloud. Every cluster names its hub in the inventory. Nothing a hub installs depends on
where the hub itself runs, so the same one can be built in another cloud.

## Not chosen
- **A pair of hubs per cloud:** one cloud's outage would stay in that cloud, but every new cloud would add two more hubs to run and upgrade.
- **A hub that takes every cluster of its own cloud:** nothing to write down, but then the hub can't move.

## Consequences
- When a hub's cloud is down, its clusters on other clouds get no deploys either. Services keep running.
- A hub needs access to every cloud it creates buckets or clusters in.
- All clusters of one provider in one environment share a hub, or two hubs would manage the same buckets.
- A rebuild elsewhere also needs OpenBao's backup and unlock key, and git, from outside the lost cloud. Backups are only planned for
  another region so far, and no drill has moved a hub yet.

Details: [GitOps bridge](../platform/gitops-bridge.md), [recovery drills](../platform/recovery-drills.md)
