# Spec: each service says where it runs

Status: **built,** except for the cleanup job.

## Goal
A service lists its providers, and has a folder for each environment it runs in. The deploy repository holds exactly that, and nothing by default.

Without them, a service can choose its regions only. It is written for every environment and every provider that is being delivered to, so `greeter` also has files
for a development cluster that isn't running.

## How a team says it
```yaml
# .stonekey/<service>/values.yaml
placement:
  providers: [kind]   # mandatory. "*" is all of them, kind too
  regions: [global]   # optional, as now
```

```text
.stonekey/<service>/development/values.yaml   # may be empty: having it is what counts
.stonekey/<service>/acceptance/values.yaml
```

**So a team decides when it goes to an environment:** it adds the folder, and the next delivery takes the service there. git doesn't keep an empty folder, so it needs the file.

| Rule | What happens otherwise |
| --- | --- |
| Providers are listed, and there is at least one environment | The check fails and says what to add |
| `kind` is one of the providers, so every service can be tried on a laptop | The check fails |
| Each name is one the platform has ([inventory](../../platform/inventory/clusters.yaml)) | The check fails and lists the valid ones |
| Each environment has a cluster of at least one listed provider | The check fails |
| `production` comes with `acceptance`, as a version has to be healthy there first | The check fails |

- **The platform decides which providers and environments exist.** A team chooses from those.
- **A listed provider without a cluster in an environment** is skipped there, and the answer says so. For example, `kind` has no beta cluster.
- **Services in one repository may differ.** They are still delivered together or not at all.

## Taking one away
Nothing stops at once. The service keeps running there on its last version, and the answer on the commit says so. The [cleanup job](unclaimed.md#when) then
takes it out of the deploy repository on its usual schedule:

| | Production | Everywhere else |
| --- | --- | --- |
| **Waits** | 14 days | 24 hours |
| **Who approves** | The platform team | Nobody |

- A service that is gone from its repository goes the same way.
- Its data follows [its own rules](data-deletion.md).
- Putting it back before then cancels it.

The job isn't built. Until it is, the platform removes them [by hand](tenant-delivery.md#requests-to-the-platform).

## Turning one off on a laptop
Every service may run on `kind`, but not all have to run at the same time. `make service-off SERVICE=<org>/<repo>/<service>` stops one on this laptop, and `service-on` brings it back.

- It is kept in `.local/`, so it changes nothing for anyone else, in the deploy repository or in the manifest.
- Its pods go. Its claims and their data stay.
- It stays off after a new delivery or a restart.

How: the hub leaves that service's folder out when it looks for services to run. It looks for claims separately, so those stay. Each switch publishes the platform again, which takes about two minutes.

## Steps
Each is a pull request of its own.
1. The renderer understands this. A service without a list of providers runs everywhere, as now.
2. `stonekey-example`, the example here and the tenant guide say where they run.
3. It becomes mandatory.
4. `service-off` and `service-on`.
5. The cleanup job takes services too, when that job is built.

## Done when
- `greeter` has a folder for `acceptance` only, and the next delivery writes nothing new for development and says that it wasn't removed there;
- each rule above has a test that fails without it;
- a service that is off stays off through a delivery, and comes back with its data.

## Decided
- **The folder is the switch for an environment,** and not a list next to it, which would say the same thing twice.
- **The providers go in `.stonekey/<service>/values.yaml`,** where the regions and the chart already are.
- **`.stonekey/<service>/` is all there is,** and its folder's name is the service's name. It replaced `catalog-info.yaml`, a Backstage file, and `deploy/`. The delivery already knows the repository.
- **It starts with a dot, like `.github/`:** it is settings and not code, and a bot will make the everyday change, the new image.
