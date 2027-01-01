// Package review says what a change does to a service, and how risky it is (docs/platform/change-review.md).
package review

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"stonekey.xyz/cli/internal/render"
)

// Run compares the service in o.ServiceDir with the one at base, and writes the answer to o.Stdout.
func Run(ctx context.Context, o render.Options, base string) error {
	work, err := os.MkdirTemp("", "stonekey-review-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(work)
	checkout := filepath.Join(work, "base")
	remove, err := Checkout(ctx, o.Root, checkout, base)
	if err != nil {
		return err
	}
	defer remove()

	before, after := filepath.Join(work, "old"), filepath.Join(work, "new")
	then, err := at(o, checkout)
	if err != nil {
		return err
	}
	if _, err := os.Stat(then.ServiceDir); err == nil {
		if log, err := rendered(ctx, then, before); err != nil {
			return fmt.Errorf("%s itself doesn't render:\n%s", base, log)
		}
	} else if !errors.Is(err, fs.ErrNotExist) {
		return err
	} else if err := os.MkdirAll(before, 0o755); err != nil {
		return err
	}
	// On top of the old output, as in a real delivery: that is how the renderer sees what Kubernetes would refuse.
	if err := os.CopyFS(after, os.DirFS(before)); err != nil {
		return err
	}
	if log, err := rendered(ctx, o, after); err != nil {
		return refused(o, "", log)
	}

	// On the version each cluster runs, and on the next one. Also when nothing changed: an API can be on its way out.
	v, err := readVersions(o)
	if err != nil {
		return err
	}
	now, next, err := v.problems(ctx, o.Root, after)
	if err != nil {
		return err
	}
	if now != nil {
		return refused(o, "Not valid on Kubernetes "+now.version+", which runs now:\n", now.text)
	}
	warning := ""
	if next != nil {
		warning = "Works now, but not on Kubernetes " + next.version + ", which is next:\n" + fenced("", next.text)
	}
	answer, err := compare(before, after, warning)
	if err != nil {
		return err
	}
	_, err = fmt.Fprintln(o.Stdout, answer)
	return err
}

// Checkout puts another commit of the platform in a folder, with the tags, for a service on an older chart.
func Checkout(ctx context.Context, root, dir, commit string) (remove func(), err error) {
	if out, err := exec.CommandContext(ctx, "git", "-C", root, "worktree", "add", "-q", "--detach", dir, commit).CombinedOutput(); err != nil {
		return nil, fmt.Errorf("can't check out %s: %w: %s", commit, err, bytes.TrimSpace(out))
	}
	// Also when this was cancelled, or git keeps listing it.
	return func() { _ = exec.Command("git", "-C", root, "worktree", "remove", "--force", dir).Run() }, nil
}

// at returns the same options for another checkout. What was pointed outside this one stays.
func at(o render.Options, checkout string) (render.Options, error) {
	for _, p := range []*string{&o.Inventory, &o.Regions, &o.Quotas, &o.TargetsDir} {
		if in, err := filepath.Rel(o.Root, *p); err == nil && filepath.IsLocal(in) {
			*p = filepath.Join(checkout, in)
		}
	}
	// A symlink on the way, such as /tmp on a Mac, would make the service look like it's outside.
	root, err := filepath.EvalSymlinks(o.Root)
	if err != nil {
		return o, err
	}
	service, err := filepath.Abs(o.ServiceDir)
	if err != nil {
		return o, err
	}
	if service, err = filepath.EvalSymlinks(service); err != nil {
		return o, err
	}
	in, err := filepath.Rel(root, service)
	if err != nil || !filepath.IsLocal(in) {
		return o, fmt.Errorf("%s isn't in %s", o.ServiceDir, o.Root)
	}
	o.Root, o.ServiceDir = checkout, filepath.Join(checkout, in)
	return o, nil
}

var noise = regexp.MustCompile(`^(rendered|note:|$)`)

// rendered renders into a folder. If that fails, it returns the end of what was said.
func rendered(ctx context.Context, o render.Options, dir string) (string, error) {
	var log bytes.Buffer
	o.GitOpsDir, o.Monorepo, o.Stdout, o.Stderr = dir, true, &log, &log
	err := render.Run(ctx, o)
	if err == nil {
		return "", nil
	}
	lines := slices.DeleteFunc(strings.Split(log.String()+"error: "+err.Error(), "\n"), noise.MatchString)
	return strings.Join(lines[max(0, len(lines)-15):], "\n"), err
}

func refused(o render.Options, why, text string) error {
	if _, err := fmt.Fprintf(o.Stdout, "**Stonekey: refused** ⛔️\n\n%s%s\n", why, fenced("", text)); err != nil {
		return err
	}
	return errors.New("the change is refused")
}

// fenced is a block that its text can't end.
func fenced(language, text string) string {
	return "~~~~" + language + "\n" + strings.ReplaceAll(text, "~~~~", "~~~") + "\n~~~~"
}
