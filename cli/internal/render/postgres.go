package render

import (
	"errors"
	"fmt"
	"path"
	"regexp"
)

// databases is the end of the name of a team's namespace for them (docs/platform/postgres.md).
const databases = "--postgres"

var databaseName = regexp.MustCompile(`^[a-z]([a-z0-9-]{0,48}[a-z0-9])?$`)

// DatabaseID is a database's ID on the hub, which has those of every cluster.
func DatabaseID(cluster, namespace, claim string) string {
	return coded(namespace+"-"+claim, cluster, namespace, claim)
}

// database is what the hub makes a claim's database from: the claim, with its defaults.
func (r *renderer) database(t target, c claim) (object, error) {
	name := c.Metadata.Labels[labelClaim]
	if !databaseName.MatchString(name) {
		return nil, fmt.Errorf("claim name '%s' must be small letters, digits and dashes for a database, start with a letter, and have at most 50", name)
	}
	if in := r.service.namespace + databases; len(in) > 63 {
		return nil, fmt.Errorf("claim %s: the databases of %s would be in namespace '%s', which is %d characters (max 63). They need a repository with a shorter name",
			name, r.service.repository, in, len(in))
	}
	spec := merge(r.platform.defaults[c.Kind], c.Spec)
	size := child(spec, "resources")
	for _, field := range []string{"cpu", "memory", "diskSize"} {
		if _, err := Amount(text(size[field])); err != nil {
			return nil, fmt.Errorf("claim %s: resources.%s: %w", name, field, err)
		}
	}
	return object{
		"cluster": t.Name, "tenant": r.service.namespace, "name": name, "majorVersion": text(spec["majorVersion"]),
		"cpu": text(size["cpu"]), "memory": text(size["memory"]), "diskSize": text(size["diskSize"]),
	}, nil
}

// keepsDisk refuses a smaller disk. The cluster does too, but only after the deploy.
func keepsDisk(old string, next claim) error {
	docs, err := decodeAll[claim](old)
	if err != nil || len(docs) != 1 {
		return err
	}
	is, now := text(docs[0].Spec["diskSize"]), text(next.Spec["diskSize"])
	before, err := Amount(is)
	if err != nil {
		return err
	}
	after, err := Amount(now)
	if err == nil && after < before {
		err = fmt.Errorf("its database has a disk of %s, and a disk can't shrink to %s", is, now)
	}
	return err
}

// databaseDemand adds up the databases that a tenant has on a cluster, also those that no claim uses any more: they still run.
func (r *renderer) databaseDemand(t target) (demand, error) {
	var d demand
	files := tree{}
	for _, all := range []tree{r.old, r.out} {
		for _, p := range all.match(t.dir() + "/_databases/*.yaml") {
			files[p] = all[p]
		}
	}
	for p, content := range files {
		docs, err := decodeAll[claim](content)
		if err != nil {
			return d, fmt.Errorf("%s: %w", p, err)
		}
		for _, c := range docs {
			if text(c.Spec["tenant"]) != r.service.namespace {
				continue
			}
			cpu, badCPU := Amount(text(c.Spec["cpu"]))
			memory, badMemory := Amount(text(c.Spec["memory"]))
			disk, badDisk := Amount(text(c.Spec["diskSize"]))
			if err := errors.Join(badCPU, badMemory, badDisk); err != nil {
				return d, fmt.Errorf("%s: %w", path.Base(p), err)
			}
			d.pods++
			d.cpu += cpu
			d.memory += memory
			d.disk += disk
		}
	}
	return d, nil
}
