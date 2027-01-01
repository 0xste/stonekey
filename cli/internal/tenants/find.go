// Package tenants looks after services in repositories of their own (docs/platform/github-delivery.md). Each step gets only the rights it
// needs (.github/workflows/tenants.yml).
package tenants

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"slices"
	"strings"
)

// Commit is one that we haven't answered.
type Commit struct {
	Repository string `json:"repository"`
	ID         string `json:"id"`
	SHA        string `json:"sha"`
	Main       bool   `json:"main"` // of the default branch, so to be delivered
}

// Finder looks for commits, through gh and its GH_TOKEN.
type Finder struct {
	App     string // the GitHub App's own name
	Ours    string // the platform's repository
	Private bool   // whether that is private
	Again   bool   // list every default branch, also if we answered: after a lock, or a change to the platform
	Warn    io.Writer
}

// shortcut: 50 a run, the rest waits for the next one. More before there are 50 repositories: with Again the same 50 come first every time.
const most = 50

// What one repository gets in a run, so that it can't take the time or the places of the others.
const (
	mostBranches   = 100 // looked at
	mostUnanswered = 10  // listed, next to its default branch
)

// Find writes, as a JSON list, the newest commit of every branch that has no answer from us, in every repository the App is installed on.
func (f Finder) Find(ctx context.Context, out io.Writer) error {
	repositories, err := f.repositories(ctx)
	if err != nil {
		return err
	}
	mains, others, failed := []Commit{}, []Commit{}, 0
	for _, r := range repositories {
		// One repository never stops another. It is looked at again in the next run.
		commits, err := f.unanswered(ctx, r)
		if err != nil {
			failed++
			f.warn("%s: %s", r.name, err)
			continue
		}
		for _, c := range commits {
			if c.Main {
				mains = append(mains, c)
			} else {
				others = append(others, c)
			}
		}
	}
	if failed > 0 && failed == len(repositories) { // then it is us, or GitHub
		return fmt.Errorf("none of %d repositories could be read", failed)
	}
	// Deliveries first, so one repository with many branches can't hold up another's.
	all := append(mains, others...)
	return json.NewEncoder(out).Encode(all[:min(most, len(all))])
}

// warn says something in the log of the workflow. It is no reason to stop.
func (f Finder) warn(format string, args ...any) {
	if f.Warn != nil {
		fmt.Fprintf(f.Warn, "::warning::%s\n", inert(fmt.Sprintf(format, args...), 500))
	}
}

// unanswered are the newest commits of one repository's branches that have no answer from us, its default branch first.
func (f Finder) unanswered(ctx context.Context, r repository) ([]Commit, error) {
	branches, err := ask(ctx, "repos/"+r.name+"/branches?per_page=100", ".[] | [.commit.sha, .name] | @tsv", 2)
	if err != nil {
		return nil, err
	}
	// The default branch first: a commit on two branches counts as that one.
	slices.SortStableFunc(branches, func(a, b []string) int {
		switch {
		case a[1] == r.main && b[1] != r.main:
			return -1
		case b[1] == r.main && a[1] != r.main:
			return 1
		}
		return 0
	})
	if len(branches) > mostBranches {
		f.warn("%s: %d of its %d branches aren't checked", r.name, len(branches)-mostBranches, len(branches))
		branches = branches[:mostBranches]
	}
	var commits []Commit
	seen, others := map[string]bool{}, 0
	for _, b := range branches {
		c := Commit{Repository: r.name, ID: r.id, SHA: b[0], Main: b[1] == r.main}
		if seen[c.SHA] {
			continue
		}
		seen[c.SHA] = true
		answered, err := f.answered(ctx, c)
		if err != nil {
			return nil, err
		}
		if answered && (!c.Main || !f.Again) {
			continue
		}
		commits = append(commits, c)
		if !c.Main {
			if others++; others == mostUnanswered {
				break // the rest in the next run
			}
		}
	}
	return commits, nil
}

// repository is a tenant's. main is its default branch.
type repository struct{ name, id, main string }

// repositories are those the App is installed on, without the ones we leave alone.
func (f Finder) repositories(ctx context.Context) ([]repository, error) {
	rows, err := ask(ctx, "installation/repositories", ".repositories[] | [.full_name, .id, .default_branch, .archived, .private] | @tsv", 5)
	var all []repository
	for _, r := range rows {
		archived, private := r[3] != "false", r[4] != "false"
		// Ours is the platform and not a tenant, also when the App is installed on it. Its example service is for tests. And our logs and
		// artifacts are public when we are: a private repository's name and files must not get there.
		if !archived && r[0] != f.Ours && (!private || f.Private) {
			all = append(all, repository{r[0], r[1], r[2]})
		}
	}
	return all, err
}

// answered counts only our own answer: a tenant can make a check with any name.
func (f Finder) answered(ctx context.Context, c Commit) (bool, error) {
	name := checkName(c.Main)
	checks, err := ask(ctx, "repos/"+c.Repository+"/commits/"+c.SHA+"/check-runs?check_name="+strings.ReplaceAll(name, " ", "%20"),
		".check_runs[] | [.name, .app.slug] | @tsv", 2)
	return slices.ContainsFunc(checks, func(r []string) bool { return r[0] == name && r[1] == f.App }), err
}

// checkName is the name of our answer. Another one for a delivery: a commit that was checked on a branch, and then became the default branch,
// still has to be delivered.
func checkName(main bool) string {
	if main {
		return "stonekey deploy"
	}
	return "stonekey"
}

// ask returns rows of this many fields from GitHub. No answer is an error, and not an empty list.
func ask(ctx context.Context, url, filter string, fields int) ([][]string, error) {
	out, err := gh(ctx, "--paginate", url, "--jq", filter)
	if err != nil {
		return nil, err
	}
	var rows [][]string
	for line := range strings.Lines(out) {
		if line = strings.TrimSuffix(line, "\n"); line == "" {
			continue
		}
		row := strings.Split(line, "\t")
		if len(row) != fields {
			return nil, fmt.Errorf("can't read GitHub's answer for %s: %q", url, line)
		}
		rows = append(rows, row)
	}
	return rows, nil
}

func gh(ctx context.Context, args ...string) (string, error) { return ghWith(ctx, "", nil, args...) }

// ghWith is gh with another token than GH_TOKEN, unless that is empty, and with something to send. Tests replace it.
var ghWith = func(ctx context.Context, token string, send []byte, args ...string) (string, error) {
	var stderr bytes.Buffer
	c := exec.CommandContext(ctx, "gh", append([]string{"api"}, args...)...)
	if token != "" {
		c.Env = append(os.Environ(), "GH_TOKEN="+token)
	}
	c.Stdin, c.Stderr = bytes.NewReader(send), &stderr
	out, err := c.Output()
	if err != nil {
		return "", fmt.Errorf("gh: %w: %s", err, strings.TrimSpace(stderr.String()))
	}
	return string(out), nil
}
