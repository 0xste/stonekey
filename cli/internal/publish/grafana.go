package publish

import (
	"bytes"
	"cmp"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"stonekey.xyz/cli/internal/render"
)

// dashboard is the short form in platform/telemetry/dashboards. Changes made on screen are lost, which its tag says.
type dashboard struct {
	Title string
	// From says whose it is, and why it isn't a vendor's. For the reader only.
	Panels []struct {
		Title string
		Query string // of metrics
		Logs  string // instead: a log search
		From  string // another store
		// Type is timeseries, logs, or stat for only the latest value. A log search that counts needs it too.
		Type, Unit, Legend string
	}
}

type object = map[string]any

// dashboards returns them as one ConfigMap. Those in everyone/ go to every workspace, those in platform/ only to the platform team's. So do the
// vendors' own in vendor/, as they are but for the title and tags (vendor/lock.yaml says where each is from).
func dashboards(dir string) (string, error) {
	data := map[string]any{}
	var order []string
	put := func(name string, v any) { data[name] = v; order = append(order, name) }
	for _, group := range []string{"everyone", "platform"} {
		files, err := filepath.Glob(filepath.Join(dir, group, "*.yaml"))
		if err != nil {
			return "", err
		}
		for _, f := range files {
			var d dashboard
			if err := render.ReadYAML(f, &d); err != nil {
				return "", err
			}
			name := strings.TrimSuffix(filepath.Base(f), ".yaml")
			panels := []object{}
			for i, p := range d.Panels {
				if p.Title == "" || p.Query == "" && p.Logs == "" {
					return "", fmt.Errorf("%s: every panel needs a title, and a query or logs", filepath.Base(f))
				}
				kind, from := "timeseries", "mimir"
				if p.Logs != "" {
					kind, from = "logs", "loki"
				}
				kind = cmp.Or(p.Type, kind)
				panels = append(panels, object{
					"id": i + 1, "title": p.Title, "type": kind,
					"gridPos":     object{"x": i % 2 * 12, "y": i / 2 * 8, "w": 12, "h": 8}, // two in a row
					"datasource":  object{"uid": cmp.Or(p.From, from)},
					"fieldConfig": object{"defaults": object{"unit": cmp.Or(p.Unit, "short"), "min": 0}, "overrides": []any{}},
					"targets": []object{{"refId": "A", "expr": cmp.Or(p.Query, p.Logs), "legendFormat": p.Legend,
						"instant": kind == "stat", "range": kind != "stat"}},
				})
			}
			put(group+"."+name+".json", object{
				"uid": "stonekey-" + name, "title": d.Title, "tags": []string{"managed-in-git", "stonekey"}, "schemaVersion": 41, "refresh": "1m",
				"time": object{"from": "now-3h", "to": "now"}, "panels": panels,
			})
		}
	}
	files, err := filepath.Glob(filepath.Join(dir, "vendor", "*.json"))
	if err != nil {
		return "", err
	}
	for _, f := range files {
		text, err := os.ReadFile(f)
		if err != nil {
			return "", err
		}
		var v object
		d := json.NewDecoder(bytes.NewReader(text))
		d.UseNumber()
		if err := d.Decode(&v); err != nil {
			return "", fmt.Errorf("%s: %w", f, err)
		}
		delete(v, "id")
		v["title"], v["tags"] = fmt.Sprint(v["title"], " (official)"), []string{"managed-in-git", "official"}
		put("platform.vendor-"+filepath.Base(f), v)
	}
	return configMap("grafana-dashboards", order, data)
}

// alert is the short form in platform/telemetry/alerts.
type alert struct {
	Name  string
	Query string // only answers for what is wrong, with a value above 0
	From  string // the store it asks, when that isn't Mimir: audit, for the audit trail in Loki
	Panel string // instead of a query: a panel of dashboards/everyone/services.yaml, to start when it goes below 0
	Level string // only when it is the same everywhere
	For   string // how long that must last
	Says  string // what broke, and for whom
	Do    string // what to do next
}

// byEnvironment is the level in production, and anywhere else, also where that isn't known.
const byEnvironment = `{{ if eq $labels.deployment_environment_name "production" }}act now{{ else }}look today{{ end }}`

// alerts returns the rules as one ConfigMap: a group for every workspace, and one more for the platform team's.
func alerts(dir string) (string, error) {
	var services dashboard
	if err := render.ReadYAML(filepath.Join(dir, "..", "dashboards", "everyone", "services.yaml"), &services); err != nil {
		return "", err
	}
	data := map[string]any{}
	var order []string
	for _, group := range []string{"everyone", "platform"} {
		var all []alert
		if err := render.ReadYAML(filepath.Join(dir, group+".yaml"), &all); err != nil {
			return "", err
		}
		rules := []object{}
		for i, a := range all {
			if a.Panel != "" {
				a.Query = ""
				for _, p := range services.Panels {
					if p.Title == a.Panel && p.Query != "" {
						a.Query = "-(" + p.Query + ") > 0"
					}
				}
			}
			if a.Name == "" || a.Query == "" || a.For == "" || a.Says == "" || a.Do == "" {
				return "", fmt.Errorf("%s.yaml: every alert needs name, for, query, says and do", group)
			}
			rules = append(rules, object{
				"uid": fmt.Sprintf("stonekey-%s-%d", group, i), "title": a.Name, "ruleGroup": group, "folderUID": "stonekey", "condition": "B", "for": a.For,
				"noDataState": "OK", "execErrState": "Error",
				"labels":      object{"level": cmp.Or(a.Level, byEnvironment)},
				"annotations": object{"summary": a.Says, "description": a.Do},
				"data": []object{
					{"refId": "A", "datasourceUid": cmp.Or(a.From, "mimir"), "relativeTimeRange": object{"from": 600, "to": 0},
						"model": object{"refId": "A", "expr": a.Query, "instant": true, "queryType": "instant"}},
					{"refId": "B", "datasourceUid": "__expr__", "relativeTimeRange": object{"from": 0, "to": 0},
						"model": object{"refId": "B", "type": "threshold", "expression": "A", "conditions": []object{{"evaluator": object{"type": "gt", "params": []int{0}}}}}},
				},
			})
		}
		order = append(order, group+".json")
		data[group+".json"] = object{"title": group, "folderUid": "stonekey", "interval": 60, "rules": rules}
	}
	return configMap("grafana-alerts", order, data)
}

// configMap returns one with a JSON file for each name, as a further document.
func configMap(name string, order []string, data map[string]any) (string, error) {
	var b strings.Builder
	fmt.Fprintf(&b, "---\napiVersion: v1\nkind: ConfigMap\nmetadata: { name: %s, namespace: telemetry }\ndata:\n", name)
	for _, file := range order {
		fmt.Fprintf(&b, "  %s: |\n    ", file)
		e := json.NewEncoder(&b) // one line
		e.SetEscapeHTML(false)
		if err := e.Encode(data[file]); err != nil {
			return "", err
		}
	}
	return b.String(), nil
}
