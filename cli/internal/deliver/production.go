package deliver

import (
	"path"
	"slices"
	"strings"
)

// production are the files of production, or of one region of it, as patterns for matches. A hub with only production clusters is
// production too: a tenant's setup there goes with the first region that needs it.
func (d *Delivery) production(region string) []string {
	var found []string
	if region == "" {
		found = []string{"clusters/*/production/**", "clusters/_hub/*/tenants/*/*/production/**"}
	}
	clusters := d.real()
	seen := map[string]bool{}
	for _, c := range clusters {
		if c.Env != "production" {
			seen[c.Hub] = true // shared with other environments
		}
	}
	for _, c := range clusters {
		if c.Env != "production" {
			continue
		}
		here := region == "" || region == c.Region
		if here && region != "" {
			found = append(found,
				"clusters/"+c.Provider+"/production/"+c.Region+"/"+c.Name+"/**",
				"clusters/"+c.Provider+"/production/"+c.Region+"/_buckets/**",
				"clusters/_hub/"+c.Hub+"/tenants/*/*/production/"+c.Name+".yaml")
		}
		if here && !seen[c.Hub] {
			found = append(found,
				"clusters/_hub/"+c.Hub+"/tenants/*/_tenant.yaml",
				"clusters/_hub/"+c.Hub+"/tenants/*/*/_owners.yaml")
		}
		seen[c.Hub] = true
	}
	return found
}

// real are the clusters that run services and aren't on somebody's laptop, in the order of the inventory.
func (d *Delivery) real() []cluster {
	return slices.DeleteFunc(slices.Clone(d.clusters), func(c cluster) bool { return c.Provider == "kind" || c.Role == "mgmt" })
}

// matches says whether a path has one of these forms. As in a shell, * is within one folder. At the end, ** is everything in it.
func matches(patterns []string, p string) bool {
	return slices.ContainsFunc(patterns, func(pattern string) bool {
		part := strings.Split(p, "/")
		if dir, ok := strings.CutSuffix(pattern, "/**"); ok {
			n := strings.Count(dir, "/") + 1
			if len(part) <= n {
				return false
			}
			pattern, part = dir, part[:n]
		}
		ok, err := path.Match(pattern, strings.Join(part, "/"))
		return err == nil && ok
	})
}
