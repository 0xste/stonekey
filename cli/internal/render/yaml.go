package render

import (
	"fmt"
	"maps"
	"os"

	"go.yaml.in/yaml/v3"
)

type object = map[string]any

// readYAML decodes the first document of a file. An empty file leaves into as it is.
func readYAML(file string, into any) error {
	text, err := os.ReadFile(file)
	if err != nil {
		return err
	}
	if err := yaml.Unmarshal(text, into); err != nil {
		return fmt.Errorf("%s: %w", file, err)
	}
	return nil
}

// merge lays over on top of base, as Helm does: maps merge, and anything else replaces.
func merge(base, over object) object {
	out := maps.Clone(base)
	if out == nil {
		out = object{}
	}
	for k, v := range over {
		b, isMap := out[k].(object)
		if o, ok := v.(object); ok && isMap {
			out[k] = merge(b, o)
		} else {
			out[k] = v
		}
	}
	return out
}

// mergeFiles merges values files, later ones on top.
func mergeFiles(files []string) (object, error) {
	values := object{}
	for _, f := range files {
		var v object
		if err := readYAML(f, &v); err != nil {
			return nil, err
		}
		values = merge(values, v)
	}
	return values, nil
}

// list returns the items of a list as text. A missing list has none.
func list(v any) []string {
	items, _ := v.([]any)
	var out []string
	for _, i := range items {
		out = append(out, text(i))
	}
	return out
}

func text(v any) string {
	if v == nil {
		return ""
	}
	return fmt.Sprint(v)
}

// child returns the map under a key, which may be missing.
func child(o object, key string) object {
	c, _ := o[key].(object)
	return c
}
