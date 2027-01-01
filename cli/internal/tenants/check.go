package tenants

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"

	"stonekey.xyz/cli/internal/check"
	"stonekey.xyz/cli/internal/deliver"
	"stonekey.xyz/cli/internal/render"
)

// The first line of an answer.
const (
	success = "success"
	failure = "failure"
	held    = "held" // delivered, but for what a LOCK holds back
)

// One repository can't hold up the others for longer. Less than the job's 10 minutes (.github/workflows/tenants.yml), which would end it without an
// answer, and then it would come back in every run.
const mostServices = 50

var patience = 7 * time.Minute

// Check checks every service in a tenant's repository, and writes the answer to a file: success or failure, and then what there is to say.
// With a patch it also saves there what to deliver.
func Check(ctx context.Context, o render.Options, repo, answer, patch string) error {
	repo, err := filepath.Abs(repo)
	if err != nil {
		return err
	}
	var log bytes.Buffer
	o.Stdout, o.Stderr = &log, &log
	c := checker{Options: o, repo: repo, patch: patch}
	if patch != "" {
		if c.delivery, err = deliver.New(ctx, o); err != nil {
			return err
		}
	}
	services, err := c.services()
	if err != nil {
		fmt.Fprintln(&log, "error:", err)
		c.broken = true
	}
	limited, cancel := context.WithTimeout(ctx, patience)
	defer cancel()
	for _, name := range services {
		err := c.check(limited, name)
		if limited.Err() != nil && ctx.Err() == nil {
			fmt.Fprintf(&log, "error: checking this repository takes longer than %s. It got as far as %s\n", patience, name)
			c.broken = true
			break
		}
		if err != nil {
			fmt.Fprintln(&log, "error:", err)
			c.broken = true
		}
	}
	var gone []string
	if patch != "" && c.broken { // all of its services or none
		if err := os.Remove(patch); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
	} else if patch != "" {
		if gone, err = c.gone(services); err != nil {
			return err
		}
	}
	return os.WriteFile(answer, []byte(c.answer(log.String(), gone)), 0o644)
}

type checker struct {
	render.Options
	repo, patch  string
	delivery     *deliver.Delivery
	broken, held bool
}

// services are the folders in .stonekey/.
func (c *checker) services() ([]string, error) {
	// A link could point at a file of ours, and its content end up in the answer.
	err := filepath.WalkDir(c.repo, func(file string, e fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if e.Name() == ".git" {
			if e.IsDir() {
				return fs.SkipDir
			}
			return nil
		}
		in, err := filepath.Rel(c.repo, file)
		if err != nil {
			return err
		}
		if e.Type()&fs.ModeSymlink != 0 && (slices.Contains([]string{"CODEOWNERS", ".github", "docs"}, e.Name()) || in == ".stonekey" || strings.HasPrefix(in, ".stonekey/")) {
			return errors.New("CODEOWNERS, .github, docs, .stonekey and what is in it can't be symlinks")
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	entries, err := os.ReadDir(filepath.Join(c.repo, ".stonekey"))
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	var names []string
	for _, e := range entries {
		if e.IsDir() && !strings.HasPrefix(e.Name(), ".") {
			names = append(names, e.Name())
		}
	}
	if len(names) == 0 {
		return nil, errors.New("no service in this repository. Add .stonekey/<service>/values.yaml")
	}
	if len(names) > mostServices {
		return nil, fmt.Errorf("%d services in this repository, and it can have %d", len(names), mostServices)
	}
	return names, nil
}

// check checks one service. Each render builds on the one before, so the last patch has every service.
func (c *checker) check(ctx context.Context, name string) error {
	dir := filepath.Join(c.repo, ".stonekey", name)
	if c.patch == "" {
		o := c.Options
		o.ServiceDir = dir
		return check.Run(ctx, o)
	}
	if err := c.delivery.Render(ctx, dir, c.patch); err != nil {
		return err
	}
	_, err := os.Stat(c.patch + ".held") // by a LOCK. The rest is delivered
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	c.held = true
	return err
}

// gone are the services of this tenant in the deploy repository that aren't in its own any more. Nothing removes them by itself
// (docs/platform/tenant-delivery.md).
func (c *checker) gone(services []string) ([]string, error) {
	dirs, err := filepath.Glob(filepath.Join(c.delivery.GitOpsDir, "clusters", "*", "*", "*", "*", strings.ToLower(c.Repository), "*"))
	if err != nil {
		return nil, err
	}
	var names []string
	for _, d := range dirs {
		if name := filepath.Base(d); !slices.Contains(services, name) {
			names = append(names, name)
		}
	}
	slices.Sort(names)
	return slices.Compact(names), nil
}

var (
	rendered = regexp.MustCompile(`^rendered [^/]*/([^/]*)/.*/([^/ ]*) \(.*\) with (chart .*)$`)
	colour   = regexp.MustCompile("\x1b\\[[0-9;]*m")
	noise    = regexp.MustCompile(`^(note:|rendered |valid: |Summary:|$)| INF `) // what it rendered where
)

// GitHub takes 65535 characters.
const (
	mostLines = 60
	mostBytes = 500
)

// answer is what the commit gets to say.
func (c *checker) answer(log string, gone []string) string {
	lines := []string{success}
	if c.broken {
		lines[0] = failure
	} else if c.held {
		lines[0] = held
	}
	if len(gone) > 0 {
		lines = append(lines, render.NotRemoved+strings.Join(gone, ", ")+". No longer in this repository: ask the platform to remove it")
	}
	var versions, rest []string
	production := false
	for line := range strings.Lines(colour.ReplaceAllString(log, "")) {
		line = strings.ReplaceAll(strings.TrimRight(line, "\r\n"), c.repo+"/", "")
		if m := rendered.FindStringSubmatch(line); m != nil {
			if c.patch != "" && m[1] == "production" {
				production = true
			} else {
				versions = append(versions, m[2]+", "+m[1]+": "+m[3])
			}
		}
		if !noise.MatchString(line) && !slices.Contains(rest, line) {
			rest = append(rest, line)
		}
	}
	slices.Sort(versions)
	lines = append(lines, slices.Compact(versions)...)
	if production {
		lines = append(lines, "production: checked, but not delivered from GitHub yet")
	}
	for _, line := range rest[max(0, len(rest)-mostLines):] {
		lines = append(lines, strings.ToValidUTF8(line[:min(mostBytes, len(line))], ""))
	}
	return strings.Join(lines, "\n") + "\n"
}
