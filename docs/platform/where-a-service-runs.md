# Spec: each service says where it runs

Status: **agreed,** nothing here is built.

## Goal
A service's own manifest lists the providers and environments it runs in. The deploy repository holds exactly that, and nothing by default.

Today a service can choose its regions only. It is written for every environment and every provider that is being delivered to, so `greeter` also has files for a
development cluster that isn't running.

## The manifest
In `deploy/base/values.yaml`, next to the regions and the chart:

```yaml
placement:
  providers: [kind]                        # mandatory. "*" is all of them, kind too
  environments: [development, acceptance]  # mandatory. No "*"
  regions: [global]                        # optional, as now
```

| Rule | What happens otherwise |
| --- | --- |
| Both lists are there, in every service | The check fails and shows the lines to add |
| `kind` is one of the providers, so every service can be tried on a laptop | The check fails |
| Each name is one the platform has ([inventory](../../platform/inventory/clusters.yaml)) | The check fails and lists the valid ones |
| Each environment has a cluster of at least one listed provider | The check fails |
| `production` comes with `acceptance`, as a version has to be healthy there first | The check fails |

- **The platform decides which providers and environments exist.** A team chooses from those.
- **A listed provider without a cluster in an environment** is skipped there, and the answer says so. For example, `kind` has no beta cluster.
- **Services in one repository may differ.** They are still delivered together or not at all.

## Taking one off the list
Nothing stops at once. The service keeps running there on its last version, and the answer on the commit says so. The [cleanup job](unclaimed.md#when) then
takes it out of the deploy repository on its usual schedule:

| | Production | Everywhere else |
| --- | --- | --- |
| **Waits** | 14 days | 24 hours |
| **Who approves** | The platform team | Nobody |

- A service that is gone from its repository goes the same way.
- Its data follows [its own rules](data-deletion.md).
- Putting it back on the list before then cancels it.

The job isn't built. Until it is, the platform removes them [by hand](tenant-delivery.md#requests-to-the-platform).

## Turning one off on a laptop
Every service may run on `kind`, but not all have to run at the same time. `make service-off SERVICE=<org>/<repo>/<service>` stops one on this laptop, and `service-on` brings it back.

- It is kept in `.local/`, so it changes nothing for anyone else, in the deploy repository or in the manifest.
- Its pods go. Its claims and their data stay.
- It stays off after a new delivery or a restart.

How: the hub leaves that service's folder out when it looks for services to run. To be tried first.

## Steps
Each is a pull request of its own.
1. The renderer understands both lists. Without them it does what it does now.
2. `stonekey-example`, the example here and the tenant guide get them.
3. Both become mandatory.
4. `service-off` and `service-on`.
5. The cleanup job takes services too, when that job is built.

## Done when
- `greeter` lists `acceptance` only, and the next delivery writes nothing new for development and says that it still runs there;
- each rule above has a test that fails without it;
- a service that is off stays off through a delivery, and comes back with its data.

## Decided
- **The lists go in `deploy/base/values.yaml`,** where the regions and the chart already are.
- **`catalog-info.yaml` should go.** It is a Backstage file, and we use three things in it: that a folder is a service, its name, and its repository, which the delivery
  already knows. That is a change of its own, after this one.
