package review

import (
	"cmp"
	"errors"
	"fmt"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"

	"stonekey.xyz/cli/internal/check"
)

// place is where something changes: an environment, and a cluster or a provider's region in it.
type place struct{ env, where string }

func (p place) compare(q place) int {
	return cmp.Or(cmp.Compare(p.env, q.env), cmp.Compare(p.where, q.where))
}

type key struct{ kind, group, namespace, name string }

func (k key) compare(l key) int {
	return cmp.Or(cmp.Compare(k.kind, l.kind), cmp.Compare(k.group, l.group), cmp.Compare(k.namespace, l.namespace), cmp.Compare(k.name, l.name))
}

type object struct {
	name string // what the team calls it
	all  map[string]any
}

// placeOf reads the place from a file's path under clusters/.
func placeOf(p []string) (place, error) {
	switch {
	case len(p) == 7 && p[0] == "_hub": // _hub/<hub>/tenants/<tenant>/<service>/<env>/<cluster>.yaml
		return place{p[5], strings.TrimSuffix(p[6], ".yaml")}, nil
	case len(p) > 2 && p[0] == "_hub": // the tenant's own objects on that hub
		return place{"all", p[1]}, nil
	case len(p) > 4 && p[3] == "_buckets":
		return place{p[1], p[0] + " in " + p[2]}, nil
	case len(p) > 4:
		return place{p[1], p[3]}, nil
	}
	return place{}, fmt.Errorf("%s: not a path the renderer writes", filepath.Join(p...))
}

// objects reads the rendered files that are wanted, by their path under clusters/.
func objects(dir string, wanted func(path []string) bool) (map[place]map[key]object, error) {
	all := map[place]map[key]object{}
	root := filepath.Join(dir, "clusters")
	err := filepath.WalkDir(root, func(file string, e fs.DirEntry, err error) error {
		if err != nil || e.IsDir() || filepath.Ext(file) != ".yaml" {
			return err
		}
		in, err := filepath.Rel(root, file)
		if err != nil {
			return err
		}
		path := strings.Split(filepath.ToSlash(in), "/")
		if !wanted(path) {
			return nil
		}
		where, err := placeOf(path)
		if err != nil {
			return err
		}
		docs, err := check.Documents(file)
		if err != nil {
			return err
		}
		for _, d := range docs {
			var about struct {
				APIVersion string `yaml:"apiVersion"`
				Kind       string
				Metadata   struct {
					Name, Namespace string
					Labels          map[string]string
				}
			}
			var o object
			if err := errors.Join(d.Decode(&about), d.Decode(&o.all)); err != nil {
				return fmt.Errorf("%s: %w", in, err)
			}
			// A claim's name in Git, not the longer one it gets per cluster.
			parts := strings.Split(about.Metadata.Name, "--")
			o.name = cmp.Or(about.Metadata.Labels["stonekey.xyz/logical-name"], parts[len(parts)-1])
			group := ""
			if g, _, ok := strings.Cut(about.APIVersion, "/"); ok {
				group = g
			}
			if all[where] == nil {
				all[where] = map[key]object{}
			}
			all[where][key{about.Kind, group, about.Metadata.Namespace, about.Metadata.Name}] = o
		}
		return nil
	})
	if errors.Is(err, fs.ErrNotExist) {
		if _, missing := os.Stat(root); missing != nil { // a service that is new
			return all, nil
		}
	}
	return all, err
}

// flat puts every leaf in out, by its path. List entries go by their name, or their type, as a route's filters have, so one more variable isn't
// a change of all after it.
func flat(value any, path string, out map[string]any) {
	switch v := value.(type) {
	case map[string]any:
		for k, in := range v {
			flat(in, path+"."+k, out)
		}
		if len(v) > 0 {
			return
		}
	case []any:
		by := ""
		for _, field := range []string{"type", "name"} {
			values := map[string]bool{}
			for _, in := range v {
				if o, ok := in.(map[string]any); ok && o[field] != nil {
					values[fmt.Sprint(o[field])] = true
				}
			}
			if len(values) == len(v) {
				by = field
			}
		}
		for i, in := range v {
			at := fmt.Sprint(i)
			if by != "" {
				at = fmt.Sprint(in.(map[string]any)[by])
			}
			flat(in, path+"["+at+"]", out)
		}
		if len(v) > 0 {
			return
		}
	}
	out[path] = value
}

// finding is something that changes, in words.
type finding struct {
	risk risk
	text string
}

const restart = "pods restart"

// changes returns the findings for one place, the riskiest first, and every changed value.
func changes(before, after map[key]object) (found []finding, details []string) {
	add := func(r risk, format string, args ...any) {
		if f := (finding{r, fmt.Sprintf(format, args...)}); !slices.Contains(found, f) {
			found = append(found, f)
		}
	}
	for _, k := range keys(before, after, key.compare) {
		a, was := before[k]
		b, is := after[k]
		name := fmt.Sprintf("%s `%s`", k.kind, plain(cmp.Or(a.name, b.name)))
		switch {
		case !was:
			details = append(details, "+ "+name)
			if len(before) > 0 {
				add(low, "new %s", name)
			} else {
				add(high, "new %s", name)
			}
		case !is:
			details = append(details, "- "+name)
			// The claim going from one cluster only disconnects it. The stored bucket is where the data is, and a full one stays (ADR 0023).
			if k.kind == "StoredBucket" {
				add(high, "%s is removed, **but only if it is empty**", name)
			} else {
				add(high, "%s is removed", name)
			}
		default:
			x, y := map[string]any{}, map[string]any{}
			flat(a.all, "", x)
			flat(b.all, "", y)
			for _, path := range keys(x, y, cmp.Compare[string]) {
				if reflect.DeepEqual(x[path], y[path]) {
					continue
				}
				details = append(details, fmt.Sprintf("  %s%s: %s -> %s", name, path, value(x[path]), value(y[path])))
				if r, text := judge(k.kind, path, x[path], y[path]); r != none {
					add(r, "%s", text)
				}
			}
			if k.kind != "Deployment" || reflect.DeepEqual(template(a), template(b)) {
				continue
			}
			switch {
			case y[".spec.replicas"] == 0:
				add(high, "no copies run")
			case y[".spec.strategy.rollingUpdate.maxUnavailable"] == 0:
				add(low, restart+", a new one before each old one goes")
			default:
				add(low, restart)
			}
		}
	}
	slices.SortStableFunc(found, func(a, b finding) int { return cmp.Compare(b.risk, a.risk) })
	return found, details
}

// template is what a Deployment makes its pods from.
func template(o object) any {
	spec, _ := o.all["spec"].(map[string]any)
	return spec["template"]
}

func value(v any) string {
	if v == nil {
		return "nothing"
	}
	return fmt.Sprint(v)
}

func keys[K comparable, V any](a, b map[K]V, compare func(K, K) int) []K {
	all := slices.AppendSeq(slices.Collect(maps.Keys(a)), maps.Keys(b))
	slices.SortFunc(all, compare)
	return slices.Compact(all)
}

// group is the same change in several places: one row.
type group struct {
	env    string
	found  []finding
	places []string
}

var order = []string{"development", "beta", "acceptance", "production"}

func (g group) order() int {
	if i := slices.Index(order, g.env); i >= 0 {
		return i
	}
	return len(order)
}

// diff is the changed values that are the same in several places.
type diff struct {
	text   string
	places []string
}

// differences between two rendered folders, in the files that are wanted.
func differences(before, after string, wanted func(path []string) bool) (groups []group, diffs []diff, err error) {
	a, err := objects(before, wanted)
	if err != nil {
		return nil, nil, err
	}
	b, err := objects(after, wanted)
	if err != nil {
		return nil, nil, err
	}
	for _, p := range keys(a, b, place.compare) {
		found, details := changes(a[p], b[p])
		if len(found) > 0 {
			i := slices.IndexFunc(groups, func(g group) bool { return g.env == p.env && slices.Equal(g.found, found) })
			if i < 0 {
				i, groups = len(groups), append(groups, group{env: p.env, found: found})
			}
			groups[i].places = append(groups[i].places, p.where)
		}
		if len(details) > 0 {
			text := strings.Join(details, "\n")
			i := slices.IndexFunc(diffs, func(d diff) bool { return d.text == text })
			if i < 0 {
				i, diffs = len(diffs), append(diffs, diff{text: text})
			}
			diffs[i].places = append(diffs[i].places, p.env+": "+p.where)
		}
	}
	slices.SortStableFunc(groups, func(a, b group) int {
		return cmp.Or(cmp.Compare(a.order(), b.order()), slices.Compare(a.places, b.places))
	})
	return groups, diffs, nil
}

// compare says what changes between two rendered folders, as Markdown.
func compare(before, after, warning string) (string, error) {
	groups, diffs, err := differences(before, after, func([]string) bool { return true })
	if err != nil {
		return "", err
	}
	worst := none
	for _, g := range groups {
		worst = max(worst, g.found[0].risk)
	}
	var s strings.Builder
	switch {
	case len(groups) == 0 && warning == "":
		return "**Stonekey: nothing changes** ✅", nil
	case len(groups) == 0:
		return "**Stonekey: nothing changes** ⚠️\n\n" + warning, nil
	case worst == high || warning != "":
		s.WriteString("**Stonekey: look before you merge** ⚠️\n")
	default:
		s.WriteString("**Stonekey: safe to merge** ✅\n")
	}
	if warning != "" {
		s.WriteString("\n" + warning + "\n")
	}
	s.WriteString("\n| Environment | Where | What changes | Risk |\n| --- | --- | --- | --- |\n")
	for _, g := range groups {
		var texts []string
		for _, f := range g.found {
			if f.risk == high && g.found[len(g.found)-1].risk != high { // so that it stands out
				f.text = "⚠️ " + f.text
			}
			texts = append(texts, f.text)
		}
		fmt.Fprintf(&s, "| %s | %s | %s | %s |\n", strings.ToUpper(g.env[:1])+g.env[1:], strings.Join(g.places, ", "), strings.Join(texts, "<br>"), g.found[0].risk)
	}
	var all []string
	for _, d := range diffs {
		all = append(all, "# "+strings.Join(d.places, ", ")+"\n"+d.text)
	}
	s.WriteString("\n<details><summary>Every changed value</summary>\n\n" + fenced("diff", strings.Join(all, "\n")) + "\n</details>")
	return s.String(), nil
}
