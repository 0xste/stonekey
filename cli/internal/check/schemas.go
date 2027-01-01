package check

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"go.yaml.in/yaml/v3"
)

// writeSchemas writes a JSON schema for every claim API, <kind>_<version>.json. Like the API server they come from the definitions, but
// they refuse a field that isn't known, where the API server would drop it.
func writeSchemas(root, dir string) error {
	files, err := filepath.Glob(filepath.Join(root, "claims", "*", "definition.yaml"))
	if err != nil {
		return err
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	for _, f := range files {
		text, err := os.ReadFile(f)
		if err != nil {
			return err
		}
		var d struct {
			Spec struct {
				Names    struct{ Kind string }
				Versions []struct {
					Name   string
					Served bool
					Schema struct {
						OpenAPI map[string]any `yaml:"openAPIV3Schema"`
					}
				}
			}
		}
		if err := yaml.Unmarshal(text, &d); err != nil {
			return fmt.Errorf("%s: %w", f, err)
		}
		for _, v := range d.Spec.Versions {
			if !v.Served {
				continue
			}
			schema := v.Schema.OpenAPI
			fields, _ := schema["properties"].(map[string]any)
			spec, _ := fields["spec"].(map[string]any)
			closed(spec)
			known, ok := spec["properties"].(map[string]any)
			if !ok {
				return fmt.Errorf("%s: version %s has no fields in spec", f, v.Name)
			}
			known["crossplane"] = map[string]any{} // the renderer's own
			out, err := json.Marshal(schema)
			if err != nil {
				return fmt.Errorf("%s: %w", f, err)
			}
			if err := os.WriteFile(filepath.Join(dir, strings.ToLower(d.Spec.Names.Kind)+"_"+v.Name+".json"), out, 0o644); err != nil {
				return err
			}
		}
	}
	return nil
}

// closed makes every object in a schema refuse fields it doesn't list.
func closed(v any) {
	switch v := v.(type) {
	case map[string]any:
		if _, lists := v["properties"].(map[string]any); lists && v["type"] == "object" {
			v["additionalProperties"] = false
		}
		for _, in := range v {
			closed(in)
		}
	case []any:
		for _, in := range v {
			closed(in)
		}
	}
}
