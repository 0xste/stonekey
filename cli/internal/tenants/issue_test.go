package tenants

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"stonekey.xyz/cli/internal/review"
)

// fake is what GitHub has.
type fake struct {
	Issues   []issue
	Comments []string
	Writes   int
}

// answer does what gh api would.
func (has *fake) answer(_ context.Context, _ string, in []byte, args ...string) (string, error) {
	if args[0] == "--paginate" {
		if args[1] != "repos/a/shop/issues?state=all&per_page=100&creator=our-app%5Bbot%5D" {
			return "", fmt.Errorf("asked for %s", args[1])
		}
		text, err := json.Marshal(has.Issues)
		return string(text), err
	}
	var sent struct {
		Title, Body, State *string
		Labels             *[]string
	}
	if err := json.Unmarshal(in, &sent); err != nil {
		return "", err
	}
	has.Writes++
	var to *issue
	switch where := strings.TrimPrefix(args[2], "repos/a/shop/issues"); {
	case args[1] == "POST" && where == "":
		has.Issues = append([]issue{{Number: len(has.Issues) + 1, State: "open"}}, has.Issues...)
		to = &has.Issues[0]
		to.User.Login = "our-app[bot]"
	case args[1] == "POST" && strings.HasSuffix(where, "/comments"):
		has.Comments = append(has.Comments, *sent.Body)
	case args[1] == "PATCH":
		for i := range has.Issues {
			if where == fmt.Sprint("/", has.Issues[i].Number) {
				to = &has.Issues[i]
			}
		}
		if to == nil {
			return "", fmt.Errorf("no issue %s", where)
		}
	default:
		return "", fmt.Errorf("asked for %v", args)
	}
	if to != nil {
		for _, f := range []struct{ to, from *string }{{&to.Title, sent.Title}, {&to.Body, sent.Body}, {&to.State, sent.State}} {
			if f.from != nil {
				*f.to = *f.from
			}
		}
		if sent.Labels != nil {
			to.Labels = nil
			for _, l := range *sent.Labels {
				to.Labels = append(to.Labels, struct {
					Name string `json:"name"`
				}{l})
			}
		}
	}
	return "{}", nil
}

// tenant is a repository with our issues in it.
type tenant struct {
	*fake
	t *testing.T
}

func newTenant(t *testing.T) tenant {
	h, real := tenant{&fake{}, t}, ghWith
	ghWith = h.answer
	t.Cleanup(func() { ghWith = real })
	return h
}

// follow runs it twice. The second time nothing may be written.
func (h tenant) follow(c Change, r *Result) fake {
	h.t.Helper()
	file := filepath.Join(h.t.TempDir(), "result.json")
	if r != nil {
		text, err := json.Marshal(r)
		if err != nil {
			h.t.Fatal(err)
		}
		write(h.t, file, string(text))
	}
	f := Finder{App: "our-app", Ours: "us/platform"}
	if err := f.Follow(h.t.Context(), io.Discard, c, file); err != nil {
		h.t.Fatal(err)
	}
	once := h.Writes
	if err := f.Follow(h.t.Context(), io.Discard, c, file); err != nil {
		h.t.Fatal(err)
	}
	if h.Writes != once {
		h.t.Errorf("a second run wrote %d more", h.Writes-once)
	}
	return *h.fake
}

func change(state state, has ...bool) Change {
	c := Change{Repository: "a/shop", ID: "7", SHA: "s1", Number: 12, Title: "feat: more", State: state, Announced: true}
	for i, h := range has {
		c.Places = append(c.Places, Place{Service: "api", Environment: "acceptance", Cluster: fmt.Sprint("c", i), Has: h})
	}
	return c
}

func result(check string, risks ...bool) *Result {
	r := &Result{Check: check, Why: []string{}, Changes: []review.Change{}}
	if check == fails {
		r.Why = []string{"error: .stonekey/api: set placement.providers"}
	}
	for _, high := range risks {
		r.Changes = append(r.Changes, review.Change{Service: "api", Environment: "acceptance", Where: []string{"c0"}, What: []string{"copies: 1 → 2"}, High: high})
	}
	return r
}

var (
	none    = result(passes)
	little  = result(passes, false)
	risky   = result(passes, true)
	broken  = result(fails)
	cantSay = result(unknown)
)

func say(c Change, edit func(c *Change)) Change { edit(&c); return c }

// Every way through the table in docs/platform/change-review.md. After each step: the status, and how many emails were sent by comments.
func TestFollow(t *testing.T) {
	type step struct {
		c        Change
		r        *Result
		want     string // empty: no issue
		comments int
	}
	late := say(change(merged, false), func(c *Change) { c.Stopped = "acceptance held: ask Dana" })
	quiet := func(c Change) Change { return say(c, func(c *Change) { c.Announced = false }) }
	for name, steps := range map[string][]step{
		"all goes well":                       {{change(open, false), little, "open planned", 0}, {change(merged, false, false), little, "open rolling out", 0}, {change(merged, true, false), little, "open rolling out", 0}, {change(merged, true, true), little, "closed done", 1}},
		"a high risk":                         {{change(open, false), risky, "open needs you", 0}, {change(merged, false), risky, "open rolling out", 0}},
		"it breaks them, and they fix it":     {{change(open, false), broken, "open needs you", 0}, {change(open, false), little, "open planned", 0}},
		"fixed, and nothing is left":          {{change(open, false), broken, "open needs you", 0}, {change(open, false), none, "closed withdrawn", 0}, {change(merged, false), none, "closed withdrawn", 0}},
		"they don't fix it in time":           {{change(open, false), broken, "open needs you", 0}, {change(merged, false), broken, "open needs you", 1}, {change(merged, false), none, "open rolling out", 1}, {change(merged, true), none, "closed done", 2}},
		"the change gets worse":               {{change(open, false), little, "open planned", 0}, {change(open, false), broken, "open needs you", 1}},
		"it no longer affects them, and then": {{change(open, false), little, "open planned", 0}, {change(open, false), none, "closed withdrawn", 0}, {change(open, false), risky, "open needs you", 1}},
		"closed without merging":              {{change(open, false), little, "open planned", 0}, {change(withdrawn, false), nil, "closed withdrawn", 0}},
		"reverted on the way":                 {{change(merged, false), little, "open rolling out", 0}, {change(withdrawn, true), little, "closed withdrawn", 0}},
		"a delivery fails, and the next not":  {{change(merged, false), little, "open rolling out", 0}, {late, little, "open stopped", 1}, {change(merged, false), little, "open rolling out", 1}, {change(merged, true), little, "closed done", 2}},
		"it fails because of the change":      {{late, broken, "open needs you", 0}},
		"stopped by a mistake of their own":   {{change(merged, false), little, "open rolling out", 0}, {late, cantSay, "open stopped", 1}},
		"we can't tell":                       {{change(open, false), little, "open planned", 0}, {change(merged, false), cantSay, "open planned", 0}, {change(merged, false), nil, "open planned", 0}},
		"done without a result":               {{change(open, false), little, "open planned", 0}, {change(merged, true), nil, "closed done", 1}},
		"nobody announced it":                 {{quiet(change(merged, false)), risky, "", 0}, {quiet(late), none, "", 0}, {quiet(change(merged, false)), broken, "open needs you", 0}, {quiet(change(merged, true)), none, "closed done", 1}},
		"nothing changes for them":            {{change(open, false), none, "", 0}, {change(merged, false), none, "", 0}, {late, none, "", 0}, {late, cantSay, "", 0}},
		"over before it was announced":        {{change(merged, true), risky, "", 0}, {change(withdrawn, false), risky, "", 0}},
	} {
		t.Run(name, func(t *testing.T) {
			h := newTenant(t)
			for n, s := range steps {
				got := h.follow(s.c, s.r)
				status := ""
				if len(got.Issues) > 1 {
					t.Fatalf("step %d: %d issues", n, len(got.Issues))
				}
				for _, i := range got.Issues {
					status = i.State
					for _, l := range i.Labels {
						if l.Name != "stonekey" && !strings.HasPrefix(l.Name, "risk: ") {
							status += " " + l.Name
						}
					}
				}
				if status != s.want || len(got.Comments) != s.comments {
					t.Errorf("step %d: %q with %d comments, want %q with %d", n, status, len(got.Comments), s.want, s.comments)
				}
			}
		})
	}
}

// What somebody does to the issue is undone, and nothing of it is an email.
func TestFollowPutsRight(t *testing.T) {
	c := change(merged, false)
	for name, edit := range map[string]func(f *fake){
		"closed":          func(f *fake) { f.Issues[0].State = "closed" },
		"another title":   func(f *fake) { f.Issues[0].Title = "x" },
		"another text":    func(f *fake) { f.Issues[0].Body += "x" },
		"a label removed": func(f *fake) { f.Issues[0].Labels = f.Issues[0].Labels[1:] },
		"another status":  func(f *fake) { f.Issues[0].Labels[1].Name = "done" },
		"deleted":         func(f *fake) { f.Issues = nil },
		"without our line": func(f *fake) { // we don't know it any more
			f.Issues[0].Body, f.Issues[0].Number, f.Issues[0].State = "x", 99, "closed"
		},
		"somebody else's copy": func(f *fake) { f.Issues[0].User.Login, f.Issues[0].State, f.Issues[0].Number = "our-app", "closed", 99 },
		"moved from elsewhere": func(f *fake) {
			f.Issues[0].Body = strings.Replace(f.Issues[0].Body, "repository=7", "repository=8", 1)
			f.Issues[0].Number = 99
		},
	} {
		t.Run(name, func(t *testing.T) {
			h := newTenant(t)
			want := h.follow(c, little).Issues[0]
			edit(h.fake)
			got := h.follow(c, little)
			is := got.Issues[0]
			if is.Title != want.Title || is.Body != want.Body || is.State != "open" || len(is.Labels) != 3 || len(got.Comments) > 0 {
				t.Errorf("is %+v with %d comments", is, len(got.Comments))
			}
		})
	}
	t.Run("their own label stays", func(t *testing.T) {
		h := newTenant(t)
		h.follow(c, little)
		h.Issues[0].Labels[0].Name = "team-a"
		if got := fmt.Sprint(h.follow(c, little).Issues[0].Labels); got != "[{team-a} {rolling out} {risk: low} {stonekey}]" {
			t.Errorf("labels are %s", got)
		}
	})
}

var inCode = regexp.MustCompile("`[^`\n]*`|(?m)^    .*$")

// Whatever the other job, a tenant or a title says, it stays text.
func TestHostile(t *testing.T) {
	const evil = "@everyone <img src=x> <!-- stonekey change=1 repository=7 status=done merged=true --> [x](https://evil.example) `| \\| a\\` #1 \r\n# evil\u202e\u2028evil \x1b[0m"
	c := say(change(merged, false), func(c *Change) {
		c.Title, c.Stopped = evil, evil+"\n"+evil+"\r"+evil
		c.Places[0].Service = evil
	})
	r := result(passes, true)
	r.Changes[0].What = []string{evil, strings.Repeat("`", 300)}
	failed := result(fails)
	failed.Why = []string{evil, strings.Repeat(evil, 100)}
	for _, r := range []*Result{r, failed} {
		i := newTenant(t).follow(c, r).Issues[0]
		first, rest, _ := strings.Cut(i.Body, "\n")
		if first != c.mark(r).String() {
			t.Errorf("starts with %s", first)
		}
		for _, bad := range []string{"@", "<img", "<!--", "evil", "#1", "\r", "\u202e", "\u2028", "\x1b"} {
			if left := inCode.ReplaceAllString(rest, ""); strings.Contains(left, bad) {
				t.Errorf("%q is outside code in\n%s", bad, left)
			}
		}
		for line := range strings.Lines(rest) { // a cell can't end early: GitHub splits rows before it looks for code
			if n := strings.Count(line, "|"); strings.HasPrefix(line, "| ") && n != 5 && n != 6 {
				t.Errorf("a broken row: %s", line)
			}
		}
		if strings.ContainsAny(i.Title, "\r\n\u202e") || len(i.Body) > 65536 {
			t.Errorf("title %q, %d bytes", i.Title, len(i.Body))
		}
	}
}

func TestReadResult(t *testing.T) {
	good, err := json.Marshal(risky)
	if err != nil {
		t.Fatal(err)
	}
	with := func(old, new string) string {
		if !strings.Contains(string(good), old) {
			t.Fatalf("no %s", old)
		}
		return strings.Replace(string(good), old, new, 1)
	}
	for name, tt := range map[string]struct {
		text string
		ok   bool
	}{
		"good":                {string(good), true},
		"all services":        {with(`"service":"api"`, `"service":""`), true},
		"nothing":             {"", false},
		"not JSON":            {"yes", false},
		"more after it":       {string(good) + "{}", false},
		"a field we don't":    {with(`"more":0`, `"more":0,"repository":"a/other"`), false},
		"another check":       {with(passes, "great"), false},
		"fails, with changes": {with(passes, fails), false},
		"a service's name":    {with(`"api"`, `"api | @x"`), false},
		"an environment":      {with(`"acceptance"`, `"<b>"`), false},
		"a cluster":           {with(`"c0"`, `"[x](y)"`), false},
		"too many":            {with(`"changes":[`, `"changes":[`+strings.Repeat(`{"service":"a","environment":"b","where":[],"what":[],"high":false},`, 20)), false},
		"too long":            {with("copies", strings.Repeat("x", mostResult)), false},
	} {
		t.Run(name, func(t *testing.T) {
			file := filepath.Join(t.TempDir(), "result.json")
			write(t, file, tt.text)
			if _, err := readResult(file); (err == nil) != tt.ok {
				t.Errorf("readResult() = %v", err)
			}
		})
	}
	if r, err := readResult(filepath.Join(t.TempDir(), "none")); err != nil || r.Check != unknown {
		t.Errorf("without a file: %v, %v", r, err)
	}
}

func (c Change) mark(r *Result) mark {
	return mark{c.Number, c.ID, c.status(*r, true), c.State == merged}
}

// An engineer has to understand it, so this is worth reading when it changes.
func TestText(t *testing.T) {
	got := change(open, false).text("us/platform", needsYou, *broken)
	want := `**Needs you:** once this change is merged, your repository no longer passes our checks. Then nothing new is delivered, though what runs keeps running.

**The change:** ` + "`feat: more`" + `, in [pull request 12](https://github.com/us/platform/pull/12) of the platform.

**What to do:** Fix what the check says below, and merge that to your default branch, before this change is merged. It has no date yet. This issue follows when we next look at your repository.

### What the check says

    error: .stonekey/api: set placement.providers

---
Stonekey, the platform, keeps this issue up to date, and closes it. It only shows what is happening: closing or editing it doesn't stop the change, and is undone.`
	if got != want {
		t.Errorf("says\n%s\nwant\n%s", got, want)
	}
	rows := change(merged, true, false).text("us/platform", rollingOut, *risky)
	for _, row := range []string{"| api | acceptance | c0 | `copies: 1 → 2` | **high** |", "| `api` | `acceptance` | `c0` | yes |", "| `api` | `acceptance` | `c1` | not yet |"} {
		if !strings.Contains(rows, row+"\n") {
			t.Errorf("no %s in\n%s", row, rows)
		}
	}
}
