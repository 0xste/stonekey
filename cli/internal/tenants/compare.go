package tenants

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"stonekey.xyz/cli/internal/render"
	"stonekey.xyz/cli/internal/review"
)

// Result is what a change does to a tenant. It was made next to the tenant's files, so whoever reads it trusts nothing in it.
type Result struct {
	Check   string          `json:"check"`
	Why     []string        `json:"why"`     // it fails
	Changes []review.Change `json:"changes"` // if it passes
	More    int             `json:"more"`    // changes that aren't listed
}

const (
	passes = "pass"
	fails  = "fail"
	// unknown: it fails without the change too, so we can't tell.
	unknown = "unknown"
)

const (
	mostChanges = 20
	mostWhat    = 5
	mostChars   = 200
	mostResult  = 256 << 10
)

var (
	released = regexp.MustCompile(`^v[0-9]+\.[0-9]+\.[0-9]+$`)
	version  = regexp.MustCompile(`^([a-z0-9-]+, [a-z]+: chart .*, platform \S+|production: checked, .*)$`) // in an answer
)

// Compare checks and renders all services of a tenant with the platform as it is before and after a change, and writes what differs.
// Each side gets the CLI that its commit names, which has to be in build/cli already. Nothing else of a commit is run.
func Compare(ctx context.Context, root string, c Change, tenant, file string) error {
	work, err := os.MkdirTemp("", "stonekey-compare-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(work)
	if tenant, err = filepath.Abs(tenant); err != nil {
		return err
	}
	s := sides{root: root, work: work, tenant: tenant, change: c}
	before, err := s.render(ctx, c.Before, "")
	if err != nil {
		return err
	}
	after, err := s.render(ctx, c.After, before.dir)
	if err != nil {
		return err
	}
	if !after.ok && c.State == merged { // a later change may have put it right
		if after, err = s.render(ctx, "HEAD", before.dir); err != nil {
			return err
		}
	}
	r := Result{Check: passes, Why: []string{}, Changes: []review.Change{}}
	switch {
	case !after.ok && !before.ok:
		r.Check = unknown
	case !after.ok:
		r.Check = fails
		r.Why = shorten(slices.DeleteFunc(after.said, func(line string) bool { return version.MatchString(line) || slices.Contains(before.said, line) }))
	case before.ok:
		all, err := review.Between(before.dir, after.dir)
		if err != nil {
			return err
		}
		r.More = max(0, len(all)-mostChanges)
		for _, c := range all[:len(all)-r.More] {
			if more := len(c.What) - mostWhat; more > 0 {
				c.What = append(c.What[:mostWhat], fmt.Sprintf("and %d more", more))
			}
			for i, w := range c.What {
				c.What[i] = inert(w, mostChars)
			}
			r.Changes = append(r.Changes, c)
		}
	}
	text, err := json.Marshal(r)
	if err != nil {
		return err
	}
	return os.WriteFile(file, text, 0o644)
}

// sides renders the same tenant with several commits of the platform.
type sides struct {
	root, work, tenant string
	change             Change
	n                  int
}

type side struct {
	dir  string // what was rendered
	ok   bool
	said []string
}

// render does one, on top of what was there, as in a real delivery.
func (s *sides) render(ctx context.Context, commit, on string) (side, error) {
	s.n++
	platform, r := filepath.Join(s.work, fmt.Sprint("platform-", s.n)), side{dir: filepath.Join(s.work, fmt.Sprint("out-", s.n))}
	remove, err := review.Checkout(ctx, s.root, platform, commit)
	if err != nil {
		return r, err
	}
	defer remove()
	named, err := os.ReadFile(filepath.Join(platform, "platform", "render", "cli-version"))
	if err != nil {
		return r, err
	}
	v := strings.TrimSpace(string(named))
	if !released.MatchString(v) {
		return r, fmt.Errorf("%s: platform/render/cli-version must be like v0.1.0", commit)
	}
	if on != "" {
		err = os.CopyFS(r.dir, os.DirFS(on))
	} else if err = os.MkdirAll(filepath.Join(r.dir, "clusters"), 0o755); err == nil {
		if err = os.WriteFile(filepath.Join(r.dir, "clusters", ".keep"), nil, 0o644); err == nil {
			_, err = render.Git(ctx, r.dir, "init", "-q")
		}
	}
	if err != nil {
		return r, err
	}
	if err := s.commit(ctx, r.dir); err != nil {
		return r, err
	}
	answer := filepath.Join(s.work, fmt.Sprint("answer-", s.n))
	// The same command as for a delivery, which leaves what it rendered in DEPLOY_DIR.
	cmd := exec.CommandContext(ctx, filepath.Join(s.root, "build", "cli", "stonekey-"+v), "--root", platform, "tenants", "check", s.tenant, answer, answer+".patch")
	cmd.Env = append(os.Environ(), "DEPLOY_DIR="+r.dir, "REPOSITORY="+s.change.Repository, "REPOSITORY_ID="+s.change.ID, "SOURCE_SHA="+s.change.SHA)
	if out, err := cmd.CombinedOutput(); err != nil {
		return r, fmt.Errorf("the check with the platform at %s: %w: %s", commit, err, out)
	}
	text, err := os.ReadFile(answer)
	if err != nil {
		return r, err
	}
	lines := strings.Split(strings.TrimSpace(strings.ReplaceAll(string(text), platform+"/", "")), "\n")
	if lines[0] != success && lines[0] != failure {
		return r, errors.New("no answer from the check")
	}
	r.ok, r.said = lines[0] == success, lines[1:]
	return r, s.commit(ctx, r.dir)
}

func (s *sides) commit(ctx context.Context, dir string) error {
	if _, err := render.Git(ctx, dir, "add", "-A"); err != nil {
		return err
	}
	_, err := render.Git(ctx, dir, "-c", "user.name="+render.BotName, "-c", "user.email="+render.BotEmail, "-c", "commit.gpgsign=false", "commit", "-q", "--allow-empty", "-m", "x")
	return err
}

var (
	plainName  = regexp.MustCompile(`^[a-z0-9-]{1,100}$`)
	plainWhere = regexp.MustCompile(`^[a-z0-9 -]{1,100}$`)
)

// readResult takes only what Compare can write. Without a file it is unknown: that job broke.
func readResult(file string) (Result, error) {
	r := Result{Check: unknown}
	f, err := os.Open(file)
	if errors.Is(err, os.ErrNotExist) {
		return r, nil
	}
	if err != nil {
		return r, err
	}
	defer f.Close()
	text, err := io.ReadAll(io.LimitReader(f, mostResult+1))
	if err != nil {
		return r, err
	}
	if len(text) > mostResult {
		return r, errors.New("the result is too long")
	}
	d := json.NewDecoder(strings.NewReader(string(text)))
	d.DisallowUnknownFields()
	if err := d.Decode(&r); err != nil {
		return r, fmt.Errorf("can't read the result: %w", err)
	}
	if _, err := d.Token(); !errors.Is(err, io.EOF) {
		return r, errors.New("there is more after the result")
	}
	if !slices.Contains([]string{passes, fails, unknown}, r.Check) || len(r.Changes) > mostChanges || r.More < 0 || r.Check != passes && len(r.Changes) > 0 {
		return r, errors.New("not a result")
	}
	for _, c := range r.Changes {
		if c.Service != "" && !plainName.MatchString(c.Service) || !plainName.MatchString(c.Environment) || len(c.What) > mostWhat+1 || len(c.Where) > 50 ||
			slices.ContainsFunc(c.Where, func(w string) bool { return !plainWhere.MatchString(w) }) {
			return r, errors.New("not a change in the result")
		}
	}
	return r, nil
}
