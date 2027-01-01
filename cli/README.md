# stonekey, the command

The platform team's scripts, one by one, as a Go program. **Nothing uses it yet.** It is for the platform team, by hand and in CI, and runs on a checkout of this repository.

`render` comes first, in place of [`stonekey-render.sh`](../platform/render/stonekey-render.sh):

- [x] Read the inventory, work out whose service it is, and where it runs
- [x] Values, charts and quotas
- [ ] Claims, network rules, and the tenant's setup on clusters and hubs
- [ ] Write the files and hold locked ones, and the command itself
- [ ] Switch to it, and delete the shell version

Before the switch it has to pass every test the shell version has.

## Different on purpose
- A values file that has the same key twice is refused. The shell version silently took the last one.
- The copies of an autoscaled service count once towards the quota. The shell version counts them about twice.

## Tests
`make test-cli`
