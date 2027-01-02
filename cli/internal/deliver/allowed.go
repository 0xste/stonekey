package deliver

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"strings"

	"go.yaml.in/yaml/v3"

	"stonekey.xyz/cli/internal/render"
)

// change is a staged change of one file.
type change struct {
	path    string
	mode    string // after it
	before  bool   // it was there
	deleted bool
}

const gone = "000000" // git's mode for no file

// changes lists what is staged.
func (d *Delivery) changes(ctx context.Context) ([]change, error) {
	out, err := d.git(ctx, "diff", "--cached", "--raw", "-z", "--no-renames")
	if err != nil {
		return nil, err
	}
	var all []change
	if out == "" {
		return nil, nil
	}
	field := strings.Split(strings.TrimSuffix(out, "\x00"), "\x00")
	for i := 0; i+1 < len(field); i += 2 {
		modes := strings.Fields(strings.TrimPrefix(field[i], ":"))
		if len(modes) != 5 {
			return nil, fmt.Errorf("can't read git's list of changes: %q", field[i])
		}
		all = append(all, change{path: field[i+1], mode: modes[1], before: modes[0] != gone, deleted: modes[1] == gone})
	}
	return all, nil
}

func (d *Delivery) refuse(format string, args ...any) error {
	return fmt.Errorf("not allowed for %s: "+format, append([]any{d.repository}, args...)...)
}

// allowed refuses the staged changes, unless each is a regular file that the renderer writes for this tenant, outside production or in
// this region. It takes nothing from the render on trust: that step read the tenant's files.
func (d *Delivery) allowed(ctx context.Context, region string) error {
	changes, err := d.changes(ctx)
	if err != nil {
		return err
	}
	if len(changes) == 0 {
		return errors.New("the patch changes nothing")
	}
	const n = `[a-z0-9-]+`
	ns, repository := regexp.QuoteMeta(d.namespace), regexp.QuoteMeta(d.repository)
	own := regexp.MustCompile(`^clusters/(` +
		`_hub/` + n + `/tenants/` + ns + `/(_tenant|` + n + `/_owners|` + n + `/` + n + `/` + n + `)\.yaml|` +
		n + `/` + n + `/` + n + `/` + n + `/(_cluster/tenants/` + ns + `/(_tenant|` + n + `)\.yaml|` + repository + `/` + n + `/(workload\.yaml|RENDER_INFO|claims/[^/[:cntrl:]]+\.yaml))|` +
		n + `/` + n + `/` + n + `/_buckets/` + n + `\.yaml)$`)
	production := d.production(region)
	var bad []string
	for _, c := range changes {
		regular := c.mode == "100644" || c.deleted
		if !regular || !own.MatchString(c.path) || matches(production, c.path) != (region != "") {
			bad = append(bad, c.path)
		}
		if c.deleted && path.Base(c.path) == "_tenant.yaml" { // no render does, and every service of the tenant would go with it
			return d.refuse("%s can't be deleted", c.path)
		}
	}
	if len(bad) > 0 {
		return d.refuse("%s", strings.Join(bad, "\n"))
	}
	for _, c := range changes {
		if strings.Contains(c.path, "/_buckets/") {
			if err := d.ownBucket(ctx, c); err != nil {
				return err
			}
		}
		// The renderer leaves out what is locked. This catches a lock added since then.
		lock := render.LockOver(c.path, func(file string) bool {
			info, err := os.Stat(filepath.Join(d.GitOpsDir, file))
			return err == nil && info.Mode().IsRegular()
		})
		if lock != "" {
			why, err := os.ReadFile(filepath.Join(d.GitOpsDir, lock))
			if err != nil {
				return err
			}
			return fmt.Errorf("locked since the render, at %s (%s); run the delivery again", lock, strings.TrimSpace(string(why)))
		}
	}
	return d.sameSetup(ctx, changes)
}

// ownBucket checks a bucket's file. It isn't in the tenant's own folder, and gives its owner access. So it must have been this tenant's
// already, or have the name that only this tenant's claim can get.
func (d *Delivery) ownBucket(ctx context.Context, c change) error {
	if c.before {
		text, err := d.git(ctx, "show", "HEAD:"+c.path)
		if err != nil {
			return err
		}
		if b, err := readBucket(text); err != nil || b.tenant() != d.namespace {
			return d.refuse("%s is another tenant's", c.path)
		}
	}
	if c.deleted { // no render does: without a claim it stays, with a mark
		return d.refuse("%s can't be deleted", c.path)
	}
	text, err := d.git(ctx, "show", ":"+c.path)
	if err != nil {
		return err
	}
	part := strings.Split(c.path, "/") // clusters, provider, environment, region, _buckets, file
	name := strings.TrimSuffix(path.Base(c.path), ".yaml")
	b, err := readBucket(text)
	if err != nil || b.tenant() != d.namespace || b.Metadata.Name != name ||
		!c.before && name != render.BucketID(part[1], part[2], part[3], d.namespace, b.Metadata.Labels["stonekey.xyz/logical-name"]) {
		return d.refuse("%s is not its bucket", c.path)
	}
	return nil
}

type bucket struct {
	Kind     string
	Metadata struct {
		Name, Namespace string
		Labels          map[string]string
	}
}

func (b bucket) tenant() string { return b.Metadata.Labels["stonekey.xyz/tenant"] }

// readBucket refuses anything but one bucket.
func readBucket(text string) (bucket, error) {
	var b, next bucket
	d := yaml.NewDecoder(bytes.NewBufferString(text))
	if err := d.Decode(&b); err != nil {
		return b, err
	}
	if err := d.Decode(&next); !errors.Is(err, io.EOF) {
		return b, errors.New("more than one object")
	}
	if b.Kind != "StoredBucket" || b.Metadata.Namespace != "stonekey-buckets" {
		return b, errors.New("not a bucket")
	}
	return b, nil
}
