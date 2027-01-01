package publish

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"go.yaml.in/yaml/v3"
)

// parse returns the documents in a file, without the empty ones. As nodes, so that comments and order stay.
func parse(text string) ([]*yaml.Node, error) {
	var docs []*yaml.Node
	d := yaml.NewDecoder(strings.NewReader(text))
	for {
		var n yaml.Node
		if err := d.Decode(&n); errors.Is(err, io.EOF) {
			return docs, nil
		} else if err != nil {
			return nil, err
		}
		if n.Content[0].Tag != "!!null" {
			docs = append(docs, &n)
		}
	}
}

func encode(docs []*yaml.Node) (string, error) {
	if len(docs) == 0 {
		return "", nil
	}
	var b bytes.Buffer
	e := yaml.NewEncoder(&b)
	e.SetIndent(2)
	for _, d := range docs {
		if err := e.Encode(d); err != nil {
			return "", err
		}
	}
	err := e.Close()
	return b.String(), err
}

// get returns what is at a path of keys, or nil.
func get(n *yaml.Node, path ...string) *yaml.Node {
	if n != nil && n.Kind == yaml.DocumentNode {
		n = n.Content[0]
	}
	for _, key := range path {
		if n == nil || n.Kind != yaml.MappingNode {
			return nil
		}
		found := (*yaml.Node)(nil)
		for i := 0; i+1 < len(n.Content); i += 2 {
			if n.Content[i].Value == key {
				found = n.Content[i+1]
			}
		}
		n = found
	}
	return n
}

// value returns the text at a path, or nothing.
func value(n *yaml.Node, path ...string) string {
	if n = get(n, path...); n == nil || n.Kind != yaml.ScalarNode || n.Tag == "!!null" {
		return ""
	}
	return n.Value
}

// items returns the list at a path.
func items(n *yaml.Node, path ...string) []*yaml.Node {
	if n = get(n, path...); n == nil || n.Kind != yaml.SequenceNode {
		return nil
	}
	return n.Content
}

// set puts a value at a path, and makes the maps on the way.
func set(n *yaml.Node, v any, path ...string) error {
	if n.Kind == yaml.DocumentNode {
		n = n.Content[0]
	}
	for _, key := range path {
		if n.Kind != yaml.MappingNode {
			return fmt.Errorf("can't set %s: not in a map", strings.Join(path, "."))
		}
		next := get(n, key)
		if next == nil {
			next = &yaml.Node{Kind: yaml.MappingNode, Tag: "!!map"}
			n.Content = append(n.Content, &yaml.Node{Kind: yaml.ScalarNode, Tag: "!!str", Value: key}, next)
		}
		n = next
	}
	return n.Encode(v)
}

// add appends a value to the list at a path.
func add(n *yaml.Node, v any, path ...string) error {
	in := get(n, path...)
	if in == nil || in.Kind != yaml.SequenceNode {
		return fmt.Errorf("no list at %s", strings.Join(path, "."))
	}
	var one yaml.Node
	if err := one.Encode(v); err != nil {
		return err
	}
	in.Content = append(in.Content, &one)
	return nil
}

var placeholder = regexp.MustCompile(`\$\{[A-Z_]+\}`)

// unfilled returns the first text with a placeholder that nobody filled in.
func unfilled(n *yaml.Node) string {
	if n.Kind == yaml.ScalarNode && n.Tag == "!!str" {
		for line := range strings.Lines(n.Value) {
			if placeholder.MatchString(line) {
				return strings.TrimSpace(line)
			}
		}
	}
	for i, c := range n.Content {
		if n.Kind == yaml.MappingNode && i%2 == 0 {
			continue
		}
		if found := unfilled(c); found != "" {
			return found
		}
	}
	return ""
}

func write(file, text string) error {
	if err := os.MkdirAll(filepath.Dir(file), 0o755); err != nil {
		return err
	}
	return os.WriteFile(file, []byte(text), 0o644)
}
