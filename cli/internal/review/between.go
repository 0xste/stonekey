package review

import (
	"io/fs"
	"path/filepath"
	"slices"
	"strings"
)

// Change is something that changes for a service, in every place where it is the same.
type Change struct {
	Service     string   `json:"service"` // empty: the setup that all of a team's services share
	Environment string   `json:"environment"`
	Where       []string `json:"where"`
	What        []string `json:"what"`
	High        bool     `json:"high"` // the risk
}

// Between says what changes for each service between two rendered folders, the riskiest first. Without what only restarts pods: that comes
// every month.
func Between(before, after string) ([]Change, error) {
	services := []string{}
	for _, dir := range []string{before, after} {
		root := filepath.Join(dir, "clusters")
		if err := filepath.WalkDir(root, func(file string, e fs.DirEntry, err error) error {
			if err != nil || e.IsDir() || filepath.Ext(file) != ".yaml" {
				return err
			}
			in, err := filepath.Rel(root, file)
			services = append(services, serviceOf(strings.Split(filepath.ToSlash(in), "/")))
			return err
		}); err != nil {
			return nil, err
		}
	}
	slices.Sort(services)
	var all []Change
	for _, s := range slices.Compact(services) {
		groups, _, err := differences(before, after, func(path []string) bool { return serviceOf(path) == s })
		if err != nil {
			return nil, err
		}
		for _, g := range groups {
			c := Change{Service: s, Environment: g.env, Where: g.places, High: g.found[0].risk == high}
			only := true
			for _, f := range g.found {
				c.What = append(c.What, strings.NewReplacer("`", "", "**", "", `\|`, "|").Replace(f.text))
				only = only && strings.HasPrefix(f.text, restart)
			}
			if !only {
				all = append(all, c)
			}
		}
	}
	slices.SortStableFunc(all, func(a, b Change) int {
		switch {
		case a.High && !b.High:
			return -1
		case b.High && !a.High:
			return 1
		}
		return 0
	})
	return all, nil
}

// serviceOf reads whose file it is from its path under clusters/. Empty for what all services of a tenant share.
func serviceOf(p []string) string {
	name := ""
	switch {
	case p[0] == "_hub" && len(p) > 5: // _hub/<hub>/tenants/<tenant>/<service>/...
		name = p[4]
	case len(p) == 8 && p[4] == "_cluster": // .../<cluster>/_cluster/tenants/<tenant>/<service>.yaml
		name = strings.TrimSuffix(p[7], ".yaml")
	case len(p) > 7: // <provider>/<env>/<region>/<cluster>/<org>/<repo>/<service>/...
		name = p[6]
	}
	if strings.HasPrefix(name, "_") {
		return ""
	}
	return name
}
