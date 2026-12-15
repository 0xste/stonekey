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

The Bucket XRD has one Composition per storage, picked by the XR's
`spec.crossplane.compositionSelector` (`stonekey.xyz/storage`), as the renderer writes it:

| Storage | Composition | Composed |
|---|---|---|
| `s3` | `bucket-s3` (`composition-s3.yaml`) | S3 `Bucket` (tags), `BucketLifecycleConfiguration` if retention, `Object` |
| `s3-compatible` | `bucket-s3-compatible` | S3 `Bucket` (no tags), `BucketLifecycleConfiguration` if retention, `Object` |
| `gcs` | `bucket-gcs` | GCS `Bucket` (labels, lifecycle rule if retention), `Object` |

Each claim in `xrs/` is turned into a hub XR the way `stonekey-render.sh` does
(`<cluster>--<name>`, labels `cluster`, `logical-name`, `tenant`, `provider`, `storage`, the
selector) and rendered for every kind cluster and for the first real cluster of each
(provider, storage). The real claims the renderer produces for `tenant/example-service`
right now (every provider, into a scratch GitOps dir under `build/crossplane-check/gitops`,
never the live repo) are rendered for every cluster that hosts them. Each render is rendered
with the Composition the selector picks (exactly one must match) and checked for:

- composed kinds, per storage (table above)
- composed names: `<xr>`, `<xr>-lifecycle`, `<xr>-bucket`, so clusters sharing a logical name
  never collide on the hub
- the physical name: it matches the convention (recomputed in bash, independently of the
  compositions), passes the S3 and GCS naming rules, and has the same value in the
  external-name, `status.bucketName` and `BUCKET_NAME`
- the bucket: region / location = `providerRegion`, `providerConfigRef` =
  `ClusterProviderConfig/<storageProviderConfig>`, `forceDestroy` off in production, tags (s3),
  no tags (s3-compatible), labels, uniform access and public access prevention (gcs)
- the ConfigMap contract: the `Object` delivers `<logical name>-bucket` into the same namespace
  on the workload cluster (`providerConfigRef` = `ClusterProviderConfig/<cluster>`), with
  `BUCKET_NAME`, `STORAGE_PROVIDER`, `BUCKET_REGION`, plus `AWS_REGION` and (when
  `storageEndpoint` is set) `AWS_ENDPOINT_URL` for s3 and s3-compatible
- for tenant claims: the renderer's path and its provider/storage labels agree with the inventory
- no warning or fatal function results
- `crossplane resource validate` of the XR and every composed resource against the XRD and the
  pinned provider schemas (provider-aws-s3, provider-gcp-storage, provider-kubernetes)

Then, across all renders: no two different (env, region, namespace, logical name) get the same
physical name; no two hub objects share an apiVersion/kind/namespace/name; and the names already
in use (`example-tenant/assets` in production eu-central and us-east) don't change, and come out
the same under all three Compositions. Every file in `invalid/` must be rejected by validate with
its `expect-error` message. Rendering must fail against `envs/missing-region.yaml`, for a
cluster with no EnvironmentConfig, for an XR without the logical-name label, and for each
Composition given a cluster of another storage. The Configuration package
(`platform/hub/crossplane/configuration-build.sh`) must build.

GCS is checked offline only: no local cluster has storage `gcs`, and the hub's `gcp`
ClusterProviderConfig is a placeholder.

## Fixture annotations

| Annotation (`tests.stonekey.xyz/...`) | Used in | Meaning |
|---|---|---|
| `observed-resources: <file>` | `xrs/` | Pass `observed/<storage>/<file>` (if it exists) or `observed/<file>` to render as existing composed resources |
| `expect-bucket-name: <name>` | `xrs/` | Expect this physical name instead of the derived one |
| `expect-error: <text>` | `invalid/` | Validate output must contain this text |

## Physical bucket names

`<prefix>-<hash>`, the same for every storage, where:

- `prefix` is `<namespace>-<logical name>`, lowercased, with every run of characters other than
  `[a-z0-9-]` turned into a single `-`, `google` replaced with `ggl`, cut to 54 characters, and
  with any trailing `-` removed. If it would start with a reserved prefix (S3: `xn--`, `sthree`,
  `amzn-s3-demo-`; GCS: `goog`), it gets `sk-` in front.
- `hash` is the first 8 hex characters of `sha256("<env>/<logical region>/<namespace>/<logical name>")`.

The cluster name and the provider are not part of the input, so moving a service between
clusters, or serving a region from another provider, keeps its bucket name. Once a bucket
exists, its name stays fixed (the composition reuses the observed external-name). The full
rationale is in the header of `platform/hub/crossplane/xrds/bucket/composition-s3.yaml`.

## Render engine on Podman

`crossplane render` runs `crossplane internal render` inside the Crossplane image. It attaches
to the container's stdin through the Docker API before starting it, and Podman's compat API
rejects that with HTTP 500. When `podman` is on the PATH, the suite instead passes
`--crossplane-binary=platform/hub/crossplane/tests/bin/podman-render-engine.sh`, which runs the same pinned
image with `podman run -i`. Set `RENDER_ENGINE=docker` on a real Docker daemon (CI) to use the
CLI's own engine, pinned with `--crossplane-version`.

## Configuration package

The XRD (`tenant/apis/bucket/definition.yaml`) and compositions are applied on the hub as plain manifests
(`publish-platform.sh` puts both in the GitOps repo's `platform/hub/crossplane/xrds/`, which Argo CD syncs) instead of
being installed as a Configuration package. Crossplane's package manager fetches with
go-containerregistry and never marks a registry as insecure: Crossplane 2.5.0 has a
`--ca-bundle-path` option and `ImageConfig` pull secrets, but no plain-HTTP option. Plain HTTP
only happens through go-containerregistry's built-in heuristic, which covers registries named
`localhost:*`, `*.localhost`, `127.0.0.1`, `::1`, or an RFC 1918 IP literal. Our registry is
`oci-registry.kube-system.svc.cluster.local:5000`, so the package manager tries HTTPS and fails.
Referencing it by ClusterIP would work, but that ties the package source to an address that
changes with every cluster. `platform/hub/crossplane/configuration-build.sh` keeps the package buildable for a
TLS registry later.
