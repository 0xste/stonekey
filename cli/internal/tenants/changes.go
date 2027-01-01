package tenants

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"

	"stonekey.xyz/cli/internal/render"
)

// Announce is the label that lets a pull request here write to tenants' repositories. GitHub lets only maintainers set it.
const Announce = "announce"

// Change is one pull request of the platform, as far as one tenant is concerned: all that GitHub and the deploy repository say about it.
type Change struct {
	Repository string  `json:"repository"` // the tenant's
	ID         string  `json:"id"`
	SHA        string  `json:"sha"` // the newest commit of its default branch
	Number     int     `json:"number"`
	Title      string  `json:"title"`
	State      state   `json:"state"`
	Why        string  `json:"why"` // it is withdrawn
	Announced  bool    `json:"announced"`
	Before     string  `json:"before"` // the platform without it
	After      string  `json:"after"`  // and with it
	Places     []Place `json:"places"`
	Stopped    string  `json:"stopped"` // what the last delivery said, if it failed since the change was merged

	merged time.Time
}

type state string

const (
	open      state = "open"
	merged    state = "merged"
	withdrawn state = "withdrawn"
)

// Place is where a service of the tenant runs.
type Place struct {
	Service     string `json:"service"`
	Environment string `json:"environment"`
	Cluster     string `json:"cluster"`
	Has         bool   `json:"has"` // the change

	commit string // of the platform that rendered it
	held   bool   // by a LOCK
}

// Follower looks for changes that an issue has to follow.
type Follower struct {
	Finder
	Root      string // a checkout of the platform's main branch, with its history
	DeployDir string // and one of the deploy repository
	Token     string // to read the platform's repository. GH_TOKEN is the App's
	Warn      io.Writer
}

// Changes writes, as a JSON list, every change that may need an issue in a tenant's repository, or has one that isn't finished.
func (f Follower) Changes(ctx context.Context, out io.Writer) error {
	repositories, err := f.repositories(ctx)
	if err != nil {
		return err
	}
	labelled, err := list[struct {
		Number int
		Pull   *struct{} `json:"pull_request"`
	}](ctx, f.Token, "repos/"+f.Ours+"/issues?labels="+Announce+"&state=all&per_page=100")
	if err != nil {
		return err
	}
	var announced []int
	for _, l := range labelled {
		if l.Pull != nil {
			announced = append(announced, l.Number)
		}
	}
	known := map[int]Change{}
	first, rest := []Change{}, []Change{}
	for _, r := range repositories {
		// One repository never stops another. Its issues stay as they are until the next run.
		if err := f.follow(ctx, r, announced, known, &first, &rest); err != nil {
			fmt.Fprintf(f.Warn, "::warning::%s: %s\n", r.name, inert(err.Error(), 500))
		}
	}
	// What nobody announced comes last, as there can be many.
	all := append(first, rest...)
	if len(all) > most {
		fmt.Fprintf(f.Warn, "::warning::%d changes wait for the next run\n", len(all)-most)
	}
	return json.NewEncoder(out).Encode(all[:min(most, len(all))])
}

// follow adds the changes for one repository.
func (f Follower) follow(ctx context.Context, r repository, announced []int, known map[int]Change, first, rest *[]Change) error {
	issues, err := f.issues(ctx, r.name, r.id)
	if err != nil {
		return err
	}
	live := map[int]bool{}
	for _, i := range issues {
		live[i.mark.change] = live[i.mark.change] || i.live()
	}
	places, err := f.places(ctx, r.name)
	if err != nil {
		return err
	}
	var head struct{ SHA string }
	if err := get(ctx, "", "repos/"+r.name+"/commits/"+url.PathEscape(r.main), &head); err != nil {
		return err
	}
	failed, when, err := f.lastFailure(ctx, r.name, head.SHA)
	if err != nil {
		return err
	}
	quiet, err := f.undelivered(ctx, places)
	if err != nil {
		return err
	}
	numbers := slices.Clone(announced)
	for n := range live {
		numbers = append(numbers, n)
	}
	slices.Sort(numbers)
	numbers = slices.Compact(numbers)
	for _, n := range quiet {
		if !slices.Contains(numbers, n) {
			numbers = append(numbers, n)
		}
	}
	for _, n := range numbers {
		c, ok := known[n]
		if !ok {
			// Somebody could have written another number in an issue, so this is no reason to stop.
			if c, err = f.change(ctx, n); err != nil {
				fmt.Fprintf(f.Warn, "::warning::change %d: %s\n", n, inert(err.Error(), 500))
				continue
			}
			known[n] = c
		}
		c.Repository, c.ID, c.SHA, c.Places = r.name, r.id, head.SHA, slices.Clone(places)
		for i, p := range c.Places {
			c.Places[i].Has = c.State == merged && f.ancestor(ctx, c.After, p.commit)
		}
		if len(places) == 0 && c.State != withdrawn {
			c.State, c.Why = withdrawn, "None of your services runs on the platform now."
		}
		if c.State == merged && when.After(c.merged) {
			c.Stopped = failed
		}
		switch {
		case c.finished() && !live[n]: // and nobody has to hear of it any more
		case c.Announced || live[n]:
			*first = append(*first, c)
		default:
			*rest = append(*rest, c)
		}
	}
	return nil
}

// finished says that nothing can come after this.
func (c Change) finished() bool { return c.State == withdrawn || c.delivered() }

func (c Change) delivered() bool {
	return c.State == merged && !slices.ContainsFunc(c.Places, func(p Place) bool { return !p.Has })
}

// change reads a pull request of the platform.
func (f Follower) change(ctx context.Context, number int) (Change, error) {
	var p struct {
		Title    string
		State    string
		Merged   bool
		Commit   string    `json:"merge_commit_sha"`
		MergedAt time.Time `json:"merged_at"`
		Labels   []struct{ Name string }
		Base     struct{ SHA string }
		Head     struct {
			SHA  string
			Repo *struct {
				Name string `json:"full_name"`
			}
		}
	}
	if err := get(ctx, f.Token, fmt.Sprintf("repos/%s/pulls/%d", f.Ours, number), &p); err != nil {
		return Change{}, err
	}
	c := Change{Number: number, Title: p.Title, State: withdrawn, merged: p.MergedAt}
	for _, l := range p.Labels {
		c.Announced = c.Announced || l.Name == Announce
	}
	own := p.Head.Repo != nil && p.Head.Repo.Name == f.Ours
	if !own {
		c.Title = fmt.Sprintf("pull request %d", number) // the title is a stranger's, who can change it at any time
	}
	switch {
	case p.Merged && f.ancestor(ctx, p.Commit, "HEAD"):
		// From here on only what is in main counts. Nobody can change that.
		title, err := render.Git(ctx, f.Root, "log", "-1", "--format=%s", p.Commit)
		if err != nil {
			return c, err
		}
		before, err := render.Git(ctx, f.Root, "rev-parse", p.Commit+"^1")
		if err != nil {
			return c, err
		}
		c.Title = strings.TrimSuffix(strings.TrimSpace(title), fmt.Sprintf(" (#%d)", number))
		c.State, c.Before, c.After = merged, strings.TrimSpace(before), p.Commit
		// As GitHub's own button and git revert write it.
		reverted, err := render.Git(ctx, f.Root, "log", "--format=%H", "-i", "-E",
			fmt.Sprintf("--grep=reverts (commit %s|(%s)?#%d([^0-9]|$))", p.Commit, regexp.QuoteMeta(f.Ours), number), p.Commit+"..HEAD")
		if err != nil {
			return c, err
		}
		if reverted != "" {
			c.State, c.Why = withdrawn, "It was taken back. What has it already goes back with the next delivery."
		}
	case p.State == "closed" && !p.Merged:
		c.Why = "The pull request was closed without merging it."
	case !c.Announced || !own: // whoever can push a branch here is one of us. A stranger's can only be announced once it is merged
		c.Why = "It isn't announced any more."
	default:
		var compared struct {
			Base struct{ SHA string } `json:"merge_base_commit"`
		}
		if err := get(ctx, f.Token, fmt.Sprintf("repos/%s/compare/%s...%s?per_page=1", f.Ours, p.Base.SHA, p.Head.SHA), &compared); err != nil {
			return c, err
		}
		c.State, c.Before, c.After = open, compared.Base.SHA, p.Head.SHA
	}
	return c, nil
}

// ancestor says whether a commit of the platform is in another one. One we don't know isn't.
func (f Follower) ancestor(ctx context.Context, commit, in string) bool {
	_, err := render.Git(ctx, f.Root, "merge-base", "--is-ancestor", commit, in)
	return err == nil
}

var hash = regexp.MustCompile(`^[0-9a-f]{7,40}$`)

// places lists where the tenant wants its services to run. What is gone from its repository stays in the deploy repository, and nothing
// delivers it any more: a service, or one in an environment. The others all get the newest version at once, except behind a LOCK.
//
// shortcut: between taking away a LOCK and the next delivery, what it held looks gone too. Better when a delivery removes what is gone.
func (f Follower) places(ctx context.Context, repository string) ([]Place, error) {
	files, err := filepath.Glob(filepath.Join(f.DeployDir, "clusters", "*", "*", "*", "*", strings.ToLower(repository), "*", "RENDER_INFO"))
	if err != nil || len(files) == 0 {
		return nil, err
	}
	folders, err := list[struct{ Name string }](ctx, "", "repos/"+repository+"/contents/.stonekey")
	if err != nil && !strings.Contains(err.Error(), "HTTP 404") { // without the folder, which is a mistake, all of them still run
		return nil, err
	}
	var all []Place
	for _, file := range files {
		var about struct {
			Service  string
			Cluster  struct{ Name, Environment string }
			Platform struct{ Commit string }
		}
		if err := render.ReadYAML(file, &about); err != nil {
			return nil, err
		}
		if len(folders) > 0 && !slices.ContainsFunc(folders, func(d struct{ Name string }) bool { return d.Name == about.Service }) {
			continue
		}
		commit := about.Platform.Commit
		if !hash.MatchString(commit) {
			commit = "none" // rendered by hand, from something that was never committed
		}
		in, err := filepath.Rel(f.DeployDir, file)
		if err != nil {
			return nil, err
		}
		held := render.LockOver(filepath.ToSlash(in), func(lock string) bool {
			_, err := os.Stat(filepath.Join(f.DeployDir, lock))
			return err == nil
		})
		all = append(all, Place{Service: about.Service, Environment: about.Cluster.Environment, Cluster: about.Cluster.Name, commit: commit, held: held != ""})
	}
	every := slices.Clone(all)
	all = slices.DeleteFunc(all, func(p Place) bool {
		return !p.held && slices.ContainsFunc(every, func(q Place) bool { return p.commit != q.commit && f.ancestor(ctx, p.commit, q.commit) })
	})
	slices.SortFunc(all, func(a, b Place) int {
		return cmp.Or(cmp.Compare(a.Service, b.Service), cmp.Compare(a.Environment, b.Environment), cmp.Compare(a.Cluster, b.Cluster))
	})
	return all, nil
}

var merge = regexp.MustCompile(`\(#([0-9]+)\)$`)

// undelivered lists the merged pull requests, the newest first, that a service doesn't have yet and that can change what we render.
func (f Follower) undelivered(ctx context.Context, places []Place) ([]int, error) {
	var all []int
	seen := map[string]bool{"none": true}
	for _, p := range places {
		if seen[p.commit] {
			continue
		}
		seen[p.commit] = true
		log, err := render.Git(ctx, f.Root, "log", "--first-parent", "--format=%s", p.commit+"..HEAD", "--",
			"charts", "claims", "platform/inventory", "platform/targets", "platform/render/cli-version", ".gitleaks.toml")
		if err != nil {
			return nil, err
		}
		for line := range strings.Lines(log) {
			if m := merge.FindStringSubmatch(strings.TrimSpace(line)); m != nil {
				if n, err := strconv.Atoi(m[1]); err == nil && !slices.Contains(all, n) {
					all = append(all, n)
				}
			}
		}
	}
	return all, nil
}

// lastFailure is what our last answer on a commit says, and when, if that delivery failed.
func (f Follower) lastFailure(ctx context.Context, repository, sha string) (string, time.Time, error) {
	var checks struct {
		Runs []struct {
			Conclusion string
			At         time.Time `json:"completed_at"`
			App        struct{ Slug string }
			Output     struct{ Summary string }
		} `json:"check_runs"`
	}
	err := get(ctx, "", "repos/"+repository+"/commits/"+sha+"/check-runs?check_name="+url.PathEscape(checkName(true)), &checks)
	for _, r := range checks.Runs { // the newest first
		if r.App.Slug != f.App {
			continue
		}
		if r.Conclusion != failure {
			break
		}
		var said []string
		for line := range strings.Lines(r.Output.Summary) {
			if text, ok := strings.CutPrefix(line, "    "); ok && !version.MatchString(strings.TrimSpace(text)) { // as Answer writes it
				said = append(said, text)
			}
		}
		return strings.Join(shorten(said), "\n"), r.At, nil
	}
	return "", time.Time{}, err
}

// get reads one answer from GitHub.
func get(ctx context.Context, token, url string, into any) error {
	out, err := ghWith(ctx, token, nil, url)
	if err != nil {
		return err
	}
	return json.Unmarshal([]byte(out), into)
}

// list reads all pages of a list.
func list[T any](ctx context.Context, token, url string) ([]T, error) {
	out, err := ghWith(ctx, token, nil, "--paginate", url)
	if err != nil {
		return nil, err
	}
	var all []T
	for d := json.NewDecoder(strings.NewReader(out)); ; {
		var page []T
		if err := d.Decode(&page); errors.Is(err, io.EOF) {
			return all, nil
		} else if err != nil {
			return nil, err
		}
		all = append(all, page...)
	}
}
