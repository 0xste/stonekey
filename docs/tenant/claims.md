# Claims

A claim declares infrastructure your service needs. You write the claim in your service repo under `deploy/**/claims/`. The platform provisions it on the right provider for each cluster and delivers the connection details into your namespace. You never see the provider, the IAM or the cloud account.

## Bucket

```yaml
# deploy/base/claims/bucket.yaml
apiVersion: platform.stonekey.xyz/v1alpha1
kind: Bucket
metadata:
  name: assets              # logical name
spec:
  lifecycle:
    retentionDays: 30       # optional, 1 to 3650; leave out for no expiry
```

| Field | Meaning |
| --- | --- |
| `metadata.name` | Logical name. Keep it short: on the hub the claim becomes `<cluster>--<name>`, which must fit in 63 characters. Lowercase letters, digits, dashes and dots, and only once per repository, because its services share a namespace. |
| `spec.lifecycle.retentionDays` | Expire objects this many days after creation. Optional. |

Unknown fields are rejected. Only the kinds on this page that are built are accepted; any other object in `claims/`, or a symlink, fails the render. A service can have as many buckets as it needs, one file each. Only `metadata.name` and `spec` are used: the renderer sets the namespace, labels and annotations, and drops anything else you write. A claim under `deploy/env/<env>/claims/` with the same filename as a base claim replaces it in that environment, for example a shorter retention in acceptance.

The schema is [`capabilities/bucket/definition.yaml`](../../capabilities/bucket/definition.yaml).

### What appears in your namespace

For each bucket, the platform writes ConfigMap `<logical name>-bucket` into your namespace on every cluster the service runs on:

| Key | Value |
| --- | --- |
| `BUCKET_NAME` | The physical bucket name |
| `STORAGE_PROVIDER` | `s3`, `s3-compatible` or `gcs` |
| `BUCKET_REGION` | The provider's real region for this cluster (for example `eu-central-1`) |
| `AWS_REGION` | Same as `BUCKET_REGION`; `s3` and `s3-compatible` only |
| `AWS_ENDPOINT_URL` | The storage endpoint, when the storage has a custom one; `s3` and `s3-compatible` only |

Read it with `envFrom`:

```yaml
# deploy/base/values.yaml
envFrom:
  - configMapRef:
      name: assets-bucket
```

The claim is ordered before the Deployment, so the ConfigMap normally exists when your pods start.

### What backs it

The storage depends on the cluster, never on your repo. The same claim gives S3 on EKS clusters, GCS on GKE clusters and the site's S3-compatible store (Garage, MinIO, Ceph RGW) on RKE2 clusters. On the local harness it's AWS Emulator or Garage. Code that reads `STORAGE_PROVIDER` and the AWS variables works everywhere.

The physical name is `<namespace>-<logical name>` plus a short hash of the provider, environment, logical region, namespace and logical name. It never changes once the bucket exists. **A service always uses the bucket of the region it runs in:** you write one claim, and each region's pods get their own bucket's name. Each region gets its own bucket, and nothing replicates between them, so a request that fails over to another region sees that region's data.

### Current gaps

- **On AWS and Google Cloud the permission is written, but your service can't use it yet:** the network still blocks the address where it gets its identity. No real cluster has been tried. On self-hosted sites the permission isn't built.
- **Your data is not copied to another region.** If a region's storage is lost, so is what was in it. Production keeps old versions for 30 days, against mistakes. If you need a copy elsewhere, ask the platform team; there is no setting for it yet.
- **Removing a claim ends your access at once, but never deletes files.** An empty bucket goes. A full one stays until the platform team empties it, so tell them whether you still need it. Renaming a claim is the same, and starts with a new, empty bucket.
- There's no replication or backup.

### Always on

- **Never public, and encrypted.** There is nothing to set. Self-hosted storage doesn't get the encryption setting: that is up to the site.
- **Old versions are kept for 30 days, in production** on AWS and Google Cloud. An object you overwrite or delete can be brought back until then. The same goes for what `retentionDays` expires, so there data is really gone 30 days after that.

## Secret

For passwords and keys, which must never be in git. The claim only names them, and there is nothing else to set:

```yaml
# deploy/base/claims/secret.yaml
apiVersion: platform.stonekey.xyz/v1alpha1
kind: Secret
metadata:
  name: db
spec:
  keys: [DB_USER, DB_PASSWORD]
```

Your service finds each value in a file, `/secrets/<name>/<KEY>`, here `/secrets/db/DB_PASSWORD`. The files are only in the pod's memory: not in an environment variable, on disk, or in a Kubernetes Secret.

- **You enter the values yourself,** on OpenBao's page, once per environment. See below.
- **A new pod waits until every value is there,** and while the platform's hub is down. Pods that already run aren't affected.
- **A changed value reaches the file within a few minutes,** without a restart. Read the file each time you connect, not only at the start.
- **Only the service that claims it can read it,** in the environment and on the clusters it runs on. Another service in your repository can't, so services that need the same value each get their own.
- **Removing the claim** removes the files and the access. The values stay in OpenBao.

### Entering the values

Owners in your repository's `CODEOWNERS` can do this, without the platform team. A new owner gets access with the next deploy.

| Line in `CODEOWNERS` | Enters secrets for | Role to sign in with |
| --- | --- | --- |
| `* @amy` | every service in the repository | `<org>--<repo>` |
| `/payments/ @bo` | the service in that folder. Write the whole path from the root, with both slashes | `<org>--<repo>--<service>` |

If a team owns the line and not you by name, add `.team` to the role. No other pattern gives access to secrets.

**Whoever can change `CODEOWNERS` can give access,** so protect the file itself: give it an owner (`/.github/CODEOWNERS @amy`) and require reviews from code owners on your main branch.

1. Open OpenBao's page. Locally, that is `make secrets-ui`, then <http://localhost:8200/ui/>.
2. Choose OIDC, and enter the role from the table. Sign in.
3. Open `http://localhost:8200/ui/vault/secrets/secret/create/<org>--<repo>/<service>/<env>/<name>` and enter a value for each key. That address fills in the path for you.

To change a value, do the same again. **Enter every key, not only the one you change:** saving replaces the whole secret, and a pod can't start while a key is missing. Nobody can read a value back, so keep your own copy if you need it. Every change is logged with who made it, never the value.

The schema is [`tenant/apis/secret/definition.yaml`](../../tenant/apis/secret/definition.yaml).

## Planned claims

Draft schemas, not implemented:

| Claim | Draft |
| --- | --- |
| `KafkaTopicsClaim`: topics a service publishes and consumes, with clients, ACLs and credentials handled by the platform | [`tenant/crds/kafka-topic/spec.yaml`](../../tenant/crds/kafka-topic/spec.yaml) |
