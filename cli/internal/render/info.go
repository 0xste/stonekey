package render

import (
	"path/filepath"

	"go.yaml.in/yaml/v3"
)

// info says what was deployed, and from what. Its file has no .yaml in its name, or Argo CD would try to deploy it.
func (r *renderer) info(t target, c chart, layers []string) (string, error) {
	var used []string
	for _, f := range layers {
		if in, err := filepath.Rel(r.repoDir(), f); err == nil && filepath.IsLocal(in) {
			f = in
		} else {
			f = r.rel(f)
		}
		used = append(used, f)
	}
	type source struct {
		Repository string
		Commit     string `yaml:",omitempty"`
	}
	type where struct {
		Name, Provider, Environment, Region string
		ProviderRegion                      string `yaml:"providerRegion"`
		Target, Storage                     string
	}
	type placed struct {
		Mode           string
		Regions        []string
		RegionalUnlock string `yaml:"regionalUnlock,omitempty"`
	}
	var doc yaml.Node
	if err := doc.Encode(struct {
		Service, Namespace string
		Source             source
		Cluster            where
		Placement          placed
		Chart              struct{ Name, Version, Source string }
		Platform           struct{ Commit, CLI string }
		Values             []string
	}{
		r.service.name, r.service.namespace,
		source{r.service.repository, r.SourceSHA},
		where{t.Name, t.Provider, t.Env, t.Region, r.platform.regions[t.Region].Providers[t.Provider], t.Target, t.Storage},
		placed{t.mode(), t.placed, t.unlock},
		struct{ Name, Version, Source string }{c.name, c.version, c.source},
		struct{ Commit, CLI string }{r.commit, r.Version},
		append(used, "platform identity"),
	}); err != nil {
		return "", err
	}
	quote(&doc)
	doc.Content[len(doc.Content)-2].HeadComment = "lowest to highest precedence"
	return encode(&doc)
}

// quote puts every value in quotes, or a commit like 12e4567 is read as a number.
func quote(n *yaml.Node) {
	for i, c := range n.Content {
		if c.Kind != yaml.ScalarNode {
			quote(c)
		} else if n.Kind == yaml.SequenceNode || i%2 == 1 {
			c.Style = yaml.DoubleQuotedStyle
		}
	}
}
