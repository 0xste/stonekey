# stonekey, the command

The platform team's scripts, one by one, as a Go program. It is for the platform team, by hand and in CI, and runs on a checkout of this repository.

| Command | Does |
| --- | --- |
| `stonekey render` | Writes a service's files for every cluster it runs on. Scripts call it through [`stonekey-render.sh`](../platform/render/stonekey-render.sh) |
| `stonekey check` | Says whether a service may be deployed, and writes nothing. Through [`validate.sh`](../platform/render/validate.sh) |
| `stonekey deliver` | Brings a tenant's files to the deploy repository: `render` saves the changes, `copy` refuses anything but the tenant's own and pushes, and `rollout` does production. |
| `stonekey publish` | Puts the platform's own layer in the GitOps repository: what Argo CD installs on the hub and on every cluster. |
| `stonekey review` | Says what a change does to a service on every cluster, and how risky it is ([design](../docs/platform/change-review.md)). It deploys nothing |
| `stonekey tenants` | Looks after services in repositories of their own: `find` lists new commits, `check` checks them, and `answer` puts the result on them. `changes`, `compare` and `issue` keep [an issue there](../docs/platform/change-review.md#one-issue-from-the-warning-to-the-end) for each platform change that matters to them. |

## Different from the scripts it replaced, on purpose
- A values file that has the same key twice is refused. The shell version silently took the last one.
- The copies of an autoscaled service count once towards the quota. The shell version counts them about twice.
- Some generated files are laid out differently, such as `RENDER_INFO` and the claims. They mean the same.
- A delivered bucket must have the name that its file has. The shell version only compared the file's name and the labels.
- A delivered database must also say the cluster, team and claim that its place and name say, as the hub goes by those.
- Every hub's Argo CD has to be happy with a tenant's setup before production goes on. The shell version looked at the first one it got.
- What is delivered but not asked for any more is called "not removed". It was called "still running", also where no cluster runs it.
- A review renders both sides with this program. The shell version used the renderer of each side, so it also showed a change of the renderer.
- In a review, a value with a line break or a `|` stays in its cell. The shell version broke the table.
- A value that isn't there is "nothing" in the details of a review too, and not `None`.
- What the platform publishes has other fingerprints of its apps' settings, and its dashboards list their fields in another order. So these apps restart once.

## Its own versions
It is versioned apart from the rest of this repository, as if it came from somebody else.

- **A version is a tag,** `cli/v0.1.0`. Merging a change doesn't release it. It can't be moved or deleted.
- **[One file](../platform/render/cli-version) names the version the platform uses.** It is built from that tag, here and on GitHub. Changing that file is a pull request with all tests, on a cluster too.
- **A change that needs both sides takes turns:** release a version that understands it, move to that version, then use it.

## Tests
`make test-cli`. A pull request that only touches this folder runs these, and none on a cluster.

To run the renderer's own suites with a version that isn't released:
```bash
(cd cli && go build -o ../build/cli/new .) && STONEKEY_CLI="$PWD/build/cli/new" make test-render test-claims
```
