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
}

// shortcut: 50 a run, the rest waits for the next one. More before there are 50 repositories: with Again the same 50 come first every time.
const most = 50

// Find writes, as a JSON list, the newest commit of every branch that has no answer from us, in every repository the App is installed on.
func (f Finder) Find(ctx context.Context, out io.Writer) error {
	repositories, err := f.repositories(ctx)
	if err != nil {
		return err
	}
	mains, others := []Commit{}, []Commit{}
	for _, r := range repositories {
		name, id, main := r.name, r.id, r.main
		branches, err := ask(ctx, "repos/"+name+"/branches?per_page=100", ".[] | [.commit.sha, .name] | @tsv", 2)
		if err != nil {
			return err
		}
		// The default branch first: a commit on two branches counts as that one.
		slices.SortStableFunc(branches, func(a, b []string) int {
			switch {
			case a[1] == main && b[1] != main:
				return -1
			case b[1] == main && a[1] != main:
				return 1
			}
			return 0
		})
		seen := map[string]bool{}
		for _, b := range branches {
			c := Commit{Repository: name, ID: id, SHA: b[0], Main: b[1] == main}
			if seen[c.SHA] {
				continue
			}
			seen[c.SHA] = true
			answered, err := f.answered(ctx, c)
			if err != nil {
				return err
			}
			switch {
			case c.Main && (f.Again || !answered):
				mains = append(mains, c)
			case !c.Main && !answered:
				others = append(others, c)
			}
		}
	}
	// Deliveries first, so one repository with many branches can't hold up another's.
	all := append(mains, others...)
	return json.NewEncoder(out).Encode(all[:min(most, len(all))])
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
