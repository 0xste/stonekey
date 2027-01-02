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

// id is what has to be different for every claim in a namespace.
func (c claim) id() string { return c.Kind + " " + c.Metadata.Labels[labelClaim] }

type claimFile struct {
	file string
	docs []claim
}

func hasBucket(claims []claimFile) bool {
	return slices.ContainsFunc(claims, func(f claimFile) bool {
		return slices.ContainsFunc(f.docs, func(c claim) bool { return c.Kind == "Bucket" })
	})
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
			if mine[c.id()] {
				return nil, fmt.Errorf("more than one claim is named: %s", c.id())
			}
			mine[c.id()] = true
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
			if mine[c.id()] {
				return nil, fmt.Errorf("%s already belongs to service %s; services in one repository need different claim names", c.id(), owner)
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

// storedBuckets writes the buckets themselves, apart from the claims that use them (docs/platform/moving-buckets.md). The first line says
// whose it is. It finds the file again, so a bucket keeps its name even if the way we make names changes.
func (r *renderer) storedBuckets(t target, claims []claimFile) error {
	dir := path.Join("clusters", t.Provider, t.Env, t.Region, "_buckets")
	for _, f := range claims {
		for _, c := range f.docs {
			if c.Kind != "Bucket" {
				continue
			}
			logical := c.Metadata.Labels[labelClaim]
			mark := fmt.Sprintf("# Bucket %s of %s/%s", logical, r.service.namespace, r.service.name)
			id := BucketID(t.Provider, t.Env, t.Region, r.service.namespace, logical)
			for _, p := range r.old.match(dir + "/*.yaml") {
				if slices.Contains(strings.Split(r.old[p], "\n"), mark) {
					id = strings.TrimSuffix(path.Base(p), ".yaml")
					break
				}
			}
			labels := maps.Clone(c.Metadata.Labels)
			delete(labels, labelCluster)
			labels["stonekey.xyz/environment"] = t.Env
			labels["stonekey.xyz/region"] = t.Region
			bucket := claim{APIVersion: c.APIVersion, Kind: "StoredBucket", Metadata: claimMetadata{Name: id, Namespace: "stonekey-buckets", Labels: labels}}
			bucket.Spec = merge(c.Spec, object{
				"environment":    t.Env,
				"providerRegion": r.platform.regions[t.Region].Providers[t.Provider],
				"crossplane":     object{"compositionSelector": object{"matchLabels": object{labelStorage: t.Storage}}},
			})
			text, err := encode(bucket)
			if err != nil {
				return err
			}
			r.out[dir+"/"+id+".yaml"] = mark + "\n# Generated by stonekey-render.sh. Removing it deletes the bucket, if it is empty.\n" + text
		}
	}
	return nil
}

// unclaimed marks a bucket's file as one that no claim uses any more. A claim that comes back writes it without the mark. Since when is in git.
func unclaimed(text string) (string, error) {
	docs, err := decodeAll[claim](text)
	if err != nil {
		return "", err
	}
	if len(docs) != 1 {
		return "", fmt.Errorf("%d objects, want one bucket", len(docs))
	}
	docs[0].Metadata.Annotations = map[string]string{"stonekey.xyz/unclaimed": "true"}
	bucket, err := encode(docs...)
	if err != nil {
		return "", err
	}
	owner, _, _ := strings.Cut(text, "\n")
	return owner + "\n# Generated by stonekey-render.sh. Nobody claims it any more, so it waits to be cleaned up. Removing it deletes the bucket, if it is empty.\n" + bucket, nil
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
	hash := sha256.Sum256([]byte(strings.Join([]string{provider, env, region, namespace, claim}, "/")))
	return fmt.Sprintf("%s-%x", strings.TrimRight(name[:min(54, len(name))], "-"), hash[:4])
}
