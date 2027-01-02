package render

import (
	"crypto/sha256"
	"fmt"
	"maps"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
)

const (
	labelClaim   = "stonekey.xyz/logical-name"
	labelCluster = "stonekey.xyz/cluster"
	labelStorage = "stonekey.xyz/storage"
)

// claim is a tenant's claim as it goes on the hub. Only its name and spec are the tenant's: any other metadata, such as annotations,
// finalizers or owners, could steer Argo CD or Crossplane there.
type claim struct {
	APIVersion string        `yaml:"apiVersion"`
	Kind       string        `yaml:"kind"`
	Metadata   claimMetadata `yaml:"metadata"`
	Spec       object        `yaml:"spec"`
}

type claimMetadata struct {
	Name        string            `yaml:"name"`
	Namespace   string            `yaml:"namespace"`
	Labels      map[string]string `yaml:"labels"`
	Annotations map[string]string `yaml:"annotations,omitempty"`
}

// ids are what has to be different for every claim in a namespace. A database's certificate is mounted like a secret of this name.
func (c claim) ids() []string {
	name := c.Metadata.Labels[labelClaim]
	if c.Kind == "Postgres" {
		return []string{"Postgres " + name, "Secret " + name + "-postgres"}
	}
	return []string{c.Kind + " " + name}
}

type claimFile struct {
	file string
	docs []claim
}

// claimed lists the names of the claims of one kind.
func claimed(claims []claimFile, kind string) []string {
	names := []string{}
	for _, f := range claims {
		for _, c := range f.docs {
			if c.Kind == kind {
				names = append(names, c.Metadata.Labels[labelClaim])
			}
		}
	}
	return names
}

var objectName = regexp.MustCompile(`^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$`)

// claims reads the service's claims for a cluster. A file replaces one with the same name in a folder before it.
func (r *renderer) claims(t target) ([]claimFile, error) {
	files := map[string][]claim{}
	for _, in := range t.overlays() {
		dir := filepath.Join(r.ServiceDir, in, "claims")
		if info, err := os.Lstat(dir); err == nil && info.Mode()&os.ModeSymlink != 0 {
			return nil, fmt.Errorf("%s: must be a regular folder", r.rel(dir))
		}
		found, err := filepath.Glob(filepath.Join(dir, "*.yaml"))
		if err != nil {
			return nil, err
		}
		for _, f := range found {
			if files[filepath.Base(f)], err = r.readClaims(t, f); err != nil {
				return nil, err
			}
		}
	}
	var out []claimFile
	mine := map[string]bool{}
	for _, name := range slices.Sorted(maps.Keys(files)) {
		for _, c := range files[name] {
			for _, id := range c.ids() {
				if mine[id] {
					return nil, fmt.Errorf("more than one claim is named: %s", id)
				}
				mine[id] = true
			}
		}
		out = append(out, claimFile{name, files[name]})
	}
	// Services in one repository share a namespace, so a shared claim name would be one shared bucket.
	for _, p := range r.old.match(path.Join(t.dir(), r.service.repository, "*", "claims", "*.yaml")) {
		owner := path.Base(path.Dir(path.Dir(p)))
		if owner == r.service.name {
			continue
		}
		others, err := decodeAll[claim](r.old[p])
		if err != nil {
			return nil, fmt.Errorf("%s: %w", p, err)
		}
		for _, c := range others {
			for _, id := range c.ids() {
				if mine[id] {
					return nil, fmt.Errorf("%s already belongs to service %s; services in one repository need different claim names", id, owner)
				}
			}
		}
	}
	return out, nil
}

func (r *renderer) readClaims(t target, file string) ([]claim, error) {
	// A link could copy any file we can read into the GitOps repository.
	if info, err := os.Lstat(file); err != nil || !info.Mode().IsRegular() {
		return nil, fmt.Errorf("%s: must be a regular file", r.rel(file))
	}
	raw, err := os.ReadFile(file)
	if err != nil {
		return nil, err
	}
	docs, err := decodeAll[claim](string(raw))
	if err != nil {
		return nil, fmt.Errorf("%s: %w", r.rel(file), err)
	}
	for i, c := range docs {
		if api := c.APIVersion + " " + c.Kind; !slices.Contains(r.platform.claimAPIs, api) {
			return nil, fmt.Errorf("%s: '%s' is not a claim; allowed: %s", r.rel(file), api, strings.Join(r.platform.claimAPIs, ","))
		}
		if why := r.platform.refuses(c.Kind, t.Cluster); why != "" {
			return nil, fmt.Errorf("%s: %s", r.rel(file), why)
		}
		if docs[i], err = r.hubClaim(t, c); err != nil {
			return nil, fmt.Errorf("%s: %w", filepath.Base(file), err)
		}
	}
	return docs, nil
}

// hubClaim turns a tenant's claim into the one on the hub. That holds the claims of every cluster, so the cluster is part of the name.
func (r *renderer) hubClaim(t target, c claim) (claim, error) {
	name := c.Metadata.Name
	if !objectName.MatchString(name) {
		return c, fmt.Errorf("claim name '%s' must be letters, digits, dashes and dots", name)
	}
	c.Metadata = claimMetadata{
		Name:      t.Name + "--" + name,
		Namespace: r.service.namespace,
		Labels: map[string]string{
			labelClaim:              name,
			labelCluster:            t.Name,
			labelStorage:            t.Storage,
			"stonekey.xyz/tenant":   r.service.namespace,
			"stonekey.xyz/service":  r.service.name,
			"stonekey.xyz/provider": t.Provider,
		},
		Annotations: map[string]string{"argocd.argoproj.io/sync-wave": "-1"}, // before the workload
	}
	if len(c.Metadata.Name) > 63 {
		return c, fmt.Errorf("hub name '%s' is %d characters (max 63); shorten the claim name", c.Metadata.Name, len(c.Metadata.Name))
	}
	if c.Spec == nil {
		c.Spec = object{}
	}
	delete(c.Spec, "crossplane")
	return c, nil
}

// removing says what happens without the file of a bucket or a database, which is where the data is.
var removing = map[string]string{
	"StoredBucket":   "Removing it deletes the bucket, if it is empty.",
	"StoredPostgres": "Removing it ends every sign-in to the database, which stays on its cluster.",
}

// stored writes the buckets and databases themselves, apart from the claims that use them (docs/platform/moving-buckets.md). The first line
// says whose it is. It finds the file again, so each keeps its name even if the way we make names changes.
func (r *renderer) stored(t target, claims []claimFile) error {
	for _, f := range claims {
		for _, c := range f.docs {
			logical := c.Metadata.Labels[labelClaim]
			labels := maps.Clone(c.Metadata.Labels)
			behind := claim{APIVersion: c.APIVersion, Kind: "Stored" + c.Kind, Metadata: claimMetadata{Labels: labels}}
			var dir string
			switch c.Kind {
			case "Bucket":
				dir = path.Join("clusters", t.Provider, t.Env, t.Region, "_buckets")
				delete(labels, labelCluster)
				labels["stonekey.xyz/environment"] = t.Env
				labels["stonekey.xyz/region"] = t.Region
				behind.Metadata.Name, behind.Metadata.Namespace = BucketID(t.Provider, t.Env, t.Region, r.service.namespace, logical), "stonekey-buckets"
				behind.Spec = merge(c.Spec, object{
					"environment":    t.Env,
					"providerRegion": r.platform.regions[t.Region].Providers[t.Provider],
					"crossplane":     object{"compositionSelector": object{"matchLabels": object{labelStorage: t.Storage}}},
				})
			case "Postgres":
				dir = t.dir() + "/_databases"
				behind.Metadata.Name, behind.Metadata.Namespace = DatabaseID(t.Name, r.service.namespace, logical), "stonekey-postgres"
				var err error
				if behind.Spec, err = r.database(t, c); err != nil {
					return err
				}
			default:
				continue
			}
			mark := fmt.Sprintf("# %s %s of %s/%s", c.Kind, logical, r.service.namespace, r.service.name)
			for _, p := range r.old.match(dir + "/*.yaml") {
				if slices.Contains(strings.Split(r.old[p], "\n"), mark) {
					behind.Metadata.Name = strings.TrimSuffix(path.Base(p), ".yaml")
					break
				}
			}
			file := dir + "/" + behind.Metadata.Name + ".yaml"
			if c.Kind == "Postgres" {
				if err := keepsDisk(r.old[file], behind); err != nil {
					return fmt.Errorf("%s: claim %s: %w", t.Name, logical, err)
				}
			}
			text, err := encode(behind)
			if err != nil {
				return err
			}
			r.out[file] = mark + "\n# Generated by stonekey-render.sh. " + removing[behind.Kind] + "\n" + text
		}
	}
	return nil
}

// unclaimed marks the file of a bucket or database as one that no claim uses any more. A claim that comes back writes it without the mark. Since when is in git.
func unclaimed(text string) (string, error) {
	docs, err := decodeAll[claim](text)
	if err != nil {
		return "", err
	}
	if len(docs) != 1 {
		return "", fmt.Errorf("%d objects, want one", len(docs))
	}
	docs[0].Metadata.Annotations = map[string]string{"stonekey.xyz/unclaimed": "true"}
	kept, err := encode(docs...)
	if err != nil {
		return "", err
	}
	owner, _, _ := strings.Cut(text, "\n")
	return owner + "\n# Generated by stonekey-render.sh. Nobody claims it any more, so it waits to be cleaned up. " + removing[docs[0].Kind] + "\n" + kept, nil
}

var (
	notInBucketNames = regexp.MustCompile(`[^a-z0-9-]+`)
	dashes           = regexp.MustCompile(`-{2,}`)
	reservedPrefix   = regexp.MustCompile(`^(xn--|sthree|amzn-s3-demo-|goog)`)
)

// BucketID is the real name of a tenant's bucket, and its ID on the hub. The cluster is not in it, so moving a service doesn't replace it.
// The whole world shares bucket names, so a hash keeps providers, environments, regions and long names apart. "google", "goog" and the
// other prefixes are reserved by Google or Amazon.
func BucketID(provider, env, region, namespace, claim string) string {
	name := strings.ToLower(namespace + "-" + claim)
	name = dashes.ReplaceAllString(notInBucketNames.ReplaceAllString(name, "-"), "-")
	name = reservedPrefix.ReplaceAllString(strings.ReplaceAll(name, "google", "ggl"), "sk-$1")
	return coded(name, provider, env, region, namespace, claim)
}

// coded shortens a name to at most 63 characters, and ends it with a code for what it stands for.
func coded(name string, of ...string) string {
	hash := sha256.Sum256([]byte(strings.Join(of, "/")))
	return fmt.Sprintf("%s-%x", strings.TrimRight(name[:min(54, len(name))], "-"), hash[:4])
}
