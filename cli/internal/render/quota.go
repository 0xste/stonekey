package render

import (
	"cmp"
	"fmt"
	"maps"
	"math"
	"path"
	"reflect"
	"regexp"
	"strconv"
	"strings"

	"go.yaml.in/yaml/v3"
)

// quota is what a tenant may ask for on a cluster, all its services together.
type quota struct{ CPU, Memory, Pods, Disk string }

// workloadDoc is what we read from the chart's output.
type workloadDoc struct {
	Kind     string
	Metadata struct{ Name string }
	Spec     struct {
		MaxReplicas *int `yaml:"maxReplicas"`
		Replicas    *int
		Selector    any
		Strategy    struct {
			RollingUpdate struct {
				MaxSurge string `yaml:"maxSurge"`
			} `yaml:"rollingUpdate"`
		}
		Template struct {
			Spec struct {
				Containers []struct {
					Resources struct{ Requests map[string]string }
				}
			}
		}
	}
}

// workloadDocs skips what isn't an object, so a broken file that is already deployed can't stop the delivery that replaces it.
func workloadDocs(text string) ([]workloadDoc, error) {
	all, err := decodeAll[yaml.Node](text)
	if err != nil {
		return nil, err
	}
	var docs []workloadDoc
	for _, n := range all {
		if n.Kind != yaml.MappingNode {
			continue
		}
		var d workloadDoc
		if err := n.Decode(&d); err != nil {
			return nil, err
		}
		docs = append(docs, d)
	}
	return docs, nil
}

// demand is what workloads ask for at most.
type demand struct{ pods, cpu, memory, disk float64 }

var (
	quantity = regexp.MustCompile(`^([0-9]+(?:\.[0-9]+)?)(m|k|M|G|T|Ki|Mi|Gi|Ti)?$`)
	units    = map[string]float64{"": 1, "m": 1e-3, "k": 1e3, "M": 1e6, "G": 1e9, "T": 1e12, "Ki": 1 << 10, "Mi": 1 << 20, "Gi": 1 << 30, "Ti": 1 << 40}
	whole    = regexp.MustCompile(`^[0-9]+$`)
	gibibyte = regexp.MustCompile(`^[0-9]+Gi$`)
)

func Amount(s string) (float64, error) {
	if s == "" {
		return 0, nil
	}
	m := quantity.FindStringSubmatch(s)
	if m == nil {
		return 0, fmt.Errorf("cannot read %s", s)
	}
	n, err := strconv.ParseFloat(m[1], 64)
	return n * units[m[2]], err
}

// asks adds up what a rendered workload can grow to. While it is updated, it has extra copies too.
func asks(workload string, updating bool) (demand, error) {
	var d demand
	docs, err := workloadDocs(workload)
	if err != nil {
		return d, err
	}
	most := 0
	for _, doc := range docs {
		if doc.Kind == "HorizontalPodAutoscaler" && doc.Spec.MaxReplicas != nil && most == 0 {
			most = *doc.Spec.MaxReplicas
		}
	}
	for _, doc := range docs {
		if doc.Kind != "Deployment" {
			continue
		}
		copies := 1.0
		if doc.Spec.Replicas != nil {
			copies = float64(*doc.Spec.Replicas)
		}
		if most > 0 {
			copies = float64(most)
		}
		if updating {
			surge := doc.Spec.Strategy.RollingUpdate.MaxSurge
			if surge == "" {
				surge = "25%"
			}
			n, err := strconv.ParseFloat(strings.TrimSuffix(surge, "%"), 64)
			if err != nil {
				return d, fmt.Errorf("cannot read maxSurge %s", surge)
			}
			if strings.HasSuffix(surge, "%") {
				n = math.Ceil(copies * n / 100)
			}
			copies += n
		}
		d.pods += copies
		for _, c := range doc.Spec.Template.Spec.Containers {
			cpu, err := Amount(c.Resources.Requests["cpu"])
			if err != nil {
				return d, err
			}
			memory, err := Amount(c.Resources.Requests["memory"])
			if err != nil {
				return d, err
			}
			d.cpu += copies * cpu
			d.memory += copies * memory
		}
	}
	return d, nil
}

// quotaFor returns what this tenant may ask for in an environment (platform/inventory/quotas.yaml).
func (r *renderer) quotaFor(env string) (quota, error) {
	file, repository := r.rel(r.Quotas), r.service.repository
	own := r.platform.quotas.Tenants[repository][env]
	if len(own) > 0 && own["reason"] == "" {
		return quota{}, fmt.Errorf("%s: more quota in %s needs a reason (%s)", repository, env, file)
	}
	v := maps.Clone(r.platform.quotas.Environments[env])
	if v == nil {
		v = map[string]string{}
	}
	maps.Copy(v, own)
	q := quota{CPU: v["cpu"], Memory: v["memory"], Pods: v["pods"], Disk: cmp.Or(v["disk"], "0Gi")}
	if !whole.MatchString(q.CPU) || !gibibyte.MatchString(q.Memory) || !whole.MatchString(q.Pods) || !gibibyte.MatchString(q.Disk) {
		return q, fmt.Errorf("%s: %s in %s needs cpu and pods as whole numbers, and memory and disk like 16Gi", file, repository, env)
	}
	return q, nil
}

// checkQuota counts all services and databases of the tenant on the cluster, with this service and its databases as they will be. So a team hears it before a deploy.
func (r *renderer) checkQuota(t target, workload string) (quota, error) {
	s := r.service
	q, err := r.quotaFor(t.Env)
	if err != nil {
		return q, err
	}
	total, err := asks(workload, true)
	if err != nil {
		return q, fmt.Errorf("%s: can't read what %s requests (cpu like 500m, memory like 512Mi): %w", t.Name, s.name, err)
	}
	pattern := path.Join(t.dir(), s.repository, "*", "workload.yaml")
	for _, p := range r.old.match(pattern) {
		if path.Base(path.Dir(p)) == s.name {
			continue
		}
		other, err := asks(r.old[p], false)
		if err != nil {
			return q, fmt.Errorf("%s: can't read what %s requests: %w", t.Name, p, err)
		}
		total.pods += other.pods
		total.cpu += other.cpu
		total.memory += other.memory
	}
	stored, err := r.databaseDemand(t)
	if err != nil {
		return q, fmt.Errorf("%s: can't read what a database asks for: %w", t.Name, err)
	}
	total.pods += stored.pods
	total.cpu += stored.cpu
	total.memory += stored.memory
	// They are checked above. Millicores and bytes, so that adding up fractions can't push it over.
	cpu, _ := Amount(q.CPU)
	memory, _ := Amount(q.Memory)
	pods, _ := Amount(q.Pods)
	disk, _ := Amount(q.Disk)
	var over []string
	if total.pods > pods {
		over = append(over, fmt.Sprintf("%.0f pods, and may have %s", total.pods, q.Pods))
	}
	if math.Round(total.cpu*1000) > cpu*1000 {
		over = append(over, fmt.Sprintf("%.6g CPUs, and may have %s", total.cpu, q.CPU))
	}
	if math.Round(total.memory) > memory {
		over = append(over, fmt.Sprintf("%.1fGi of memory, and may have %s", total.memory/(1<<30), q.Memory))
	}
	if stored.disk > disk {
		over = append(over, fmt.Sprintf("%.1fGi of disk, and may have %s", stored.disk/(1<<30), q.Disk))
	}
	if len(over) > 0 {
		also := ""
		if stored.pods > 0 {
			also = fmt.Sprintf(" and its databases (%.0f, claimed or not)", stored.pods)
		}
		return q, fmt.Errorf("%s: with this, the services of %s%s can ask for %s. Lower the copies or requests, or ask for more in platform/inventory/quotas.yaml",
			t.Name, s.repository, also, strings.Join(over, ", "))
	}
	return q, nil
}

// checkSelectors refuses a change to a Deployment's selector, which Kubernetes never allows. Argo CD would fail on every cluster, one
// after another. A chart did this once.
func (r *renderer) checkSelectors(t target, before, after string) error {
	selectors := func(text string) (map[string]any, error) {
		docs, err := workloadDocs(text)
		found := map[string]any{}
		for _, d := range docs {
			if d.Kind == "Deployment" {
				found[d.Metadata.Name] = d.Spec.Selector
			}
		}
		return found, err
	}
	was, err := selectors(before)
	if err != nil {
		return err
	}
	is, err := selectors(after)
	if err != nil {
		return err
	}
	for name, selector := range is {
		if old, ok := was[name]; ok && !reflect.DeepEqual(old, selector) {
			return fmt.Errorf("%s: the chart changes the selector of Deployment %s, which Kubernetes refuses. Put the old labels back in the chart", t.Name, name)
		}
	}
	return nil
}
