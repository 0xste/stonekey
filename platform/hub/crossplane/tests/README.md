# Crossplane offline tests

```bash
platform/hub/crossplane/tests/crossplane-check.sh        # or: make test-crossplane
```

No cluster, no kubectl. Needs the `crossplane` CLI (mise pins 2.5.0), yq v4, and a Docker API
(`DOCKER_HOST`, default `unix:///var/run/docker.sock`; a rootful Podman machine serves the same path).
The first run pulls the function images, the Crossplane image and the provider schemas, which
are cached in `build/.crossplane-cache`. Later runs take about a minute. Output, including every
rendered file, lands in `build/crossplane-check/`.

## What it checks

Crossplane runs on the hub (`local-mgmt-1`) and holds the XRs of every workload cluster. The
suite asks `publish-platform.sh --environments` for the `EnvironmentConfig <cluster>` of EVERY
workload cluster in `platform/inventory/clusters.yaml` (eks, gke, rke2 and kind; label
`stonekey.xyz/cluster`, data `cluster`, `env`, `region` (logical), `provider`, `providerRegion`,
`storage`, `storageEndpoint` (kind only), `storageProviderConfig`, `providerConfig`), so the
tests use exactly what gets published. Every render gets all of them at once, so the
composition's label selector must pick the right one.

A claim is two objects on the hub ([why](../../../../docs/platform/moving-buckets.md)): the bucket itself (`StoredBucket`), and the `Bucket`
that connects one service on one cluster to it. The first has one Composition per storage, picked by its
`spec.crossplane.compositionSelector` (`stonekey.xyz/storage`), as the renderer writes it:

| Storage | `StoredBucket` makes | The claim makes |
|---|---|---|
| `s3` | S3 `Bucket` (tags), its safety settings, `BucketLifecycleConfiguration` | `RolePolicy` for the claiming service, `Object` |
| `s3-compatible` | S3 `Bucket` (no tags), `BucketLifecycleConfiguration` if retention | `Object` |
| `gcs` | GCS `Bucket` (labels, safety, lifecycle rule) | `BucketIAMMember` for the claiming service, `Object` |

Each claim in `xrs/` is turned into a hub XR the way `stonekey-render.sh` does
(`<cluster>--<name>`, labels `cluster`, `logical-name`, `tenant`, `provider`, `storage`)
with the bucket behind it, and rendered for every kind cluster and for the first real cluster of each
(provider, storage). The real claims the renderer produces for `tenant/example-service`
right now (every provider, into a scratch GitOps dir under `build/crossplane-check/gitops`,
never the live repo) are rendered for every cluster that hosts them. Each render is rendered
with the Composition the selector picks (exactly one must match) and checked for:

- the physical name: it matches the convention (recomputed in bash, independently of the
  renderer), passes the S3 and GCS naming rules, and has the same value in the
  external-name, `status.bucketName` and `BUCKET_NAME`
- `minimal` and `lifecycle` (and `dotted-name` on GCS): the whole output equals the reviewed file in
  `expected/`. After an intended change, run with `UPDATE=1` and review the diff
- on S3 and GCS: exactly one service is given access, the one that claims the bucket
- for tenant claims: the renderer's path and its provider/storage labels agree with the inventory
- no warning or fatal function results
- `crossplane resource validate` of the XR and every composed resource against the XRD and the
  pinned provider schemas (provider-aws-s3, provider-gcp-storage, provider-kubernetes)

Then, across all renders: no two different (provider, env, region, namespace, logical name) get the
same physical name, and no two hub objects share an apiVersion/kind/namespace/name. Every file in `invalid/` must be rejected by validate with
its `expect-error` message. Rendering must fail against `envs/missing-region.yaml`, for a
cluster with no EnvironmentConfig, for an XR without its labels, and for a claim whose only
bucket belongs to another tenant, or sits in the tenant's own namespace. A claim must not be Ready before its bucket is.

GCS is checked offline only: no local cluster has storage `gcs`, and the hub's `gcp`
ClusterProviderConfig is a placeholder.

## Fixture annotations

| Annotation (`tests.stonekey.xyz/...`) | Used in | Meaning |
|---|---|---|
| `observed-resources: <file>` | `xrs/` | Pass `observed/<storage>/<file>` (if it exists) or `observed/<file>` to render as existing composed resources |
| `expect-bucket-name: <name>` | `xrs/` | Expect this physical name instead of the derived one |
| `expect-error: <text>` | `invalid/` | Validate output must contain this text |

## Physical bucket names

`<prefix>-<hash>`, where:

- `prefix` is `<namespace>-<logical name>`, lowercased, with every run of characters other than
  `[a-z0-9-]` turned into a single `-`, `google` replaced with `ggl`, cut to 54 characters, and
  with any trailing `-` removed. If it would start with a reserved prefix (S3: `xn--`, `sthree`,
  `amzn-s3-demo-`; GCS: `goog`), it gets `sk-` in front.
- `hash` is the first 8 hex characters of `sha256("<provider>/<env>/<logical region>/<namespace>/<logical name>")`.

The cluster is not part of the input, so moving a service between clusters keeps its bucket. Once a bucket
has a file in the GitOps repo, its name stays fixed: the renderer reuses it (`bucket_id` in
`local/scripts/gitops-init.sh`, `stored_buckets` in `platform/render/stonekey-render.sh`).

## Render engine on Podman

`crossplane render` runs `crossplane internal render` inside the Crossplane image. It attaches
to the container's stdin through the Docker API before starting it, and Podman's compat API
rejects that with HTTP 500. When `podman` is on the PATH, the suite instead passes
`--crossplane-binary=platform/hub/crossplane/tests/bin/podman-render-engine.sh`, which runs the same pinned
image with `podman run -i`. Set `RENDER_ENGINE=docker` on a real Docker daemon (CI) to use the
CLI's own engine, pinned with `--crossplane-version`.
