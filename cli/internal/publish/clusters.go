package publish

import (
	"crypto/sha256"
	"embed"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"text/template"

	"stonekey.xyz/cli/internal/render"
)

//go:embed templates
var files embed.FS

var templates = template.Must(template.New("").Funcs(template.FuncMap{"join": strings.Join}).ParseFS(files, "templates/cluster.yaml.tmpl", "templates/environment.yaml.tmpl"))

func fill(name string, data any) (string, error) {
	var b strings.Builder
	err := templates.ExecuteTemplate(&b, name, data)
	return b.String(), err
}

// Each works on the hub and on workload clusters (Services without a selector, to the storage next to the clusters, written by
// local/scripts/storage.sh and register-cluster.sh), so compositions hand it to workloads as is.
const (
	awsEmulator  = "http://aws-emulator.aws-emulator.svc.cluster.local:4566"
	s3Compatible = "http://s3-compatible.s3-compatible.svc.cluster.local:3900"
)

// credentials to create storage with (platform/hub/crossplane/config).
var credentials = map[string]string{"s3": "default", "s3-compatible": "s3-compatible", "gcs": "gcp"}

var s3Region = regexp.MustCompile(`(?m)^\s*s3_region\s*=\s*"([^"]+)"`)

// environment returns what compositions know about a cluster, and how the hub reaches it.
func environment(o render.Options, c render.Cluster, regions map[string]render.Region) (string, error) {
	e := struct {
		render.Cluster
		ProviderRegion, Endpoint, Credentials string
	}{Cluster: c, ProviderRegion: regions[c.Region].Providers[c.Provider], Credentials: credentials[c.Storage]}
	if e.ProviderRegion == "" {
		return "", fmt.Errorf("%s: no %s mapping for region '%s' in %s", c.Name, c.Provider, c.Region, o.Regions)
	}
	if e.Credentials == "" {
		return "", fmt.Errorf("%s: unknown storage '%s' (want s3, gcs or s3-compatible)", c.Name, c.Storage)
	}
	if c.Provider == "kind" {
		switch c.Storage {
		case "s3":
			e.Endpoint = awsEmulator
		case "s3-compatible":
			e.Endpoint = s3Compatible
			settings := filepath.Join(o.Root, "local", "storage", "garage.toml")
			text, err := os.ReadFile(settings)
			if err != nil {
				return "", err
			}
			// It rejects any other region.
			if m := s3Region.FindSubmatch(text); m == nil {
				return "", fmt.Errorf("no s3_region in %s", settings)
			} else if string(m[1]) != e.ProviderRegion {
				return "", fmt.Errorf("%s: providerRegion %s != the S3-compatible server's region %s (%s)", c.Name, e.ProviderRegion, m[1], settings)
			}
		default:
			return "", fmt.Errorf("%s: kind clusters support storage s3 or s3-compatible, not %s", c.Name, c.Storage)
		}
	}
	return fill("environment.yaml.tmpl", e)
}

var exact = regexp.MustCompile(`^[0-9]+\.[0-9]+\.[0-9]+$`)

// localCluster returns Cluster API's objects for a cluster that the hub makes on this machine (docs/platform/clusters.md).
func localCluster(root string, c render.Cluster) (string, error) {
	if !exact.MatchString(c.Kubernetes) {
		return "", fmt.Errorf("%s: kubernetes must be an exact version, like 1.35.8, on a local workload cluster", c.Name)
	}
	var images map[string]string
	if err := render.ReadYAML(filepath.Join(root, "local", "machines", "images.yaml"), &images); err != nil {
		return "", err
	}
	image := images["v"+c.Kubernetes]
	if image == "" {
		return "", fmt.Errorf("%s: no machine image for Kubernetes %s in local/machines/images.yaml", c.Name, c.Kubernetes)
	}
	return fill("cluster.yaml.tmpl", struct {
		render.Cluster
		Image string
	}{c, image})
}

// class is what the machines of every local cluster are like, the same three as in local/kind/workload.yaml. With a class, Cluster API upgrades
// the control plane first, and then one group of machines at a time.
//
// A template can't be changed, only replaced by one with another name. So the name is from the text, comments included: changing anything in
// templates/class.yaml.tmpl replaces every machine. That is why its first line still names the script it came from.
func class(root string) (string, error) {
	text, err := files.ReadFile("templates/class.yaml.tmpl")
	if err != nil {
		return "", err
	}
	policy, err := os.ReadFile(filepath.Join(root, "local", "kind", "audit-policy.yaml"))
	if err != nil {
		return "", err
	}
	const indent = "              "
	all := strings.Replace(string(text), "AUDIT_POLICY", indent+strings.ReplaceAll(strings.TrimRight(string(policy), "\n"), "\n", "\n"+indent), 1)
	return strings.ReplaceAll(all, "HASH", fmt.Sprintf("%x", sha256.Sum256([]byte(all)))[:8]), nil
}
