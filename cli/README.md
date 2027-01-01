# stonekey, the command

The platform team's scripts, one by one, as a Go program. **Nothing uses it yet.** It is for the platform team, by hand and in CI, and runs on a checkout of this repository.

`render` comes first, in place of [`stonekey-render.sh`](../platform/render/stonekey-render.sh):

- [x] Read the inventory, work out whose service it is, and where it runs
- [x] Values, charts and quotas
- [x] Claims, network rules, and the tenant's setup on clusters and hubs
- [x] Write the files and hold locked ones, and the command itself
- [ ] Switch to it, and delete the shell version

Before the switch it has to pass every test the shell version has.

## Different on purpose
- A values file that has the same key twice is refused. The shell version silently took the last one.
- The copies of an autoscaled service count once towards the quota. The shell version counts them about twice.
- Some generated files are laid out differently, such as `RENDER_INFO` and the claims. They mean the same.

## Its own versions
It is versioned apart from the rest of this repository, as if it came from somebody else.

- **A version is a tag,** `cli/v0.1.0`. Merging a change doesn't release it. The first one comes with the switch.
- **From then on, one file names the version the platform uses.** It is built from that tag, here and on GitHub. Changing that file is a pull request with all tests, on a cluster too.
- **A change that needs both sides takes turns:** release a version that understands it, move to that version, then use it.

## Tests
`make test-cli`. A pull request that only touches this folder runs these, and none on a cluster.
