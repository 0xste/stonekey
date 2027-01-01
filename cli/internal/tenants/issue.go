package tenants

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"unicode"

	"stonekey.xyz/cli/internal/review"
)

// status is where a change is, for a team. Also a label, with spaces.
type status string

const (
	needsYou       status = "needs-you"
	planned        status = "planned"
	rollingOut     status = "rolling-out"
	stopped        status = "stopped"
	done           status = "done"
	noLongerComing status = "withdrawn"
)

func (s status) final() bool { return s == done || s == noLongerComing }

func (s status) label() string { return strings.ReplaceAll(string(s), "-", " ") }

// mark is the first line of our issues, which GitHub doesn't show. It says what the issue is for, and what it last said.
type mark struct {
	change int
	id     string // of the tenant's repository. An issue can be moved to another one
	status status
	merged bool
}

func (m mark) String() string {
	return fmt.Sprintf("<!-- stonekey change=%d repository=%s status=%s merged=%t -->", m.change, m.id, m.status, m.merged)
}

var marked = regexp.MustCompile(`^<!-- stonekey change=([0-9]{1,9}) repository=([0-9]+) status=([a-z-]+) merged=(true|false) -->`)

type issue struct {
	Number int    `json:"number"`
	Title  string `json:"title"`
	Body   string `json:"body"`
	State  string `json:"state"`
	Labels []struct {
		Name string `json:"name"`
	} `json:"labels"`
	User struct {
		Login string `json:"login"`
	} `json:"user"`

	mark mark
}

// live is an issue that isn't finished. One that somebody else closed isn't.
func (i issue) live() bool { return i.State == "open" || !i.mark.status.final() }

// issues are our own in a tenant's repository. Nobody else can open one in the App's name.
func (f Finder) issues(ctx context.Context, repository, id string) ([]issue, error) {
	bot := f.App + "[bot]"
	all, err := list[issue](ctx, "", "repos/"+repository+"/issues?state=all&per_page=100&creator="+f.App+"%5Bbot%5D")
	var found []issue
	for _, i := range all {
		m := marked.FindStringSubmatch(i.Body)
		if m == nil || i.User.Login != bot || m[2] != id {
			continue
		}
		n, _ := strconv.Atoi(m[1]) // only digits
		i.mark = mark{n, m[2], status(m[3]), m[4] == "true"}
		found = append(found, i)
	}
	return found, err
}

// status says where the change is. Empty: there is nothing to say, or nothing we know, and the issue stays as it is.
func (c Change) status(r Result, live bool) status {
	affected := r.Check == fails || len(r.Changes) > 0
	switch {
	case c.finished() && !live:
		return ""
	case c.State == withdrawn:
		return noLongerComing
	case c.delivered():
		return done
	// A merged change that nobody announced is worth an issue only if it breaks them.
	case !live && (!affected || !c.Announced && r.Check != fails):
		return ""
	case r.Check == fails:
		return needsYou
	case c.State == merged && c.Stopped != "":
		return stopped
	case r.Check == unknown:
		return ""
	case c.State == merged:
		return rollingOut
	case !affected:
		return noLongerComing
	case r.high():
		return needsYou
	}
	return planned
}

func (r Result) high() bool {
	return r.Check == fails || slices.ContainsFunc(r.Changes, func(c review.Change) bool { return c.High })
}

// Follow makes the issue for a change say what is true now: it opens, edits, closes and reopens it, or does nothing.
func (f Finder) Follow(ctx context.Context, out io.Writer, c Change, file string) error {
	r, err := readResult(file)
	if err != nil {
		return err
	}
	issues, err := f.issues(ctx, c.Repository, c.ID)
	if err != nil {
		return err
	}
	var old *issue
	for _, i := range issues { // the newest first. An open one counts more
		if i.mark.change == c.Number && (old == nil || old.State != "open" && i.State == "open") {
			old = &i
		}
	}
	now := c.status(r, old != nil && old.live())
	name := fmt.Sprintf("%s, change %d", c.Repository, c.Number)
	if now == "" {
		fmt.Fprintf(out, "%s: nothing to say\n", name)
		return nil
	}
	m := mark{c.Number, c.ID, now, c.State == merged}
	title, body := "Platform change: "+inert(c.Title, 150), m.String()+"\n"+c.text(f.Ours, now, r)
	state, reason := "open", ""
	if now == done {
		state, reason = "closed", "completed"
	} else if now == noLongerComing {
		state, reason = "closed", "not_planned"
	}
	issuesURL := "repos/" + c.Repository + "/issues"
	if old == nil {
		err := send(ctx, "POST", issuesURL, map[string]any{"title": title, "body": body, "labels": labels(nil, now, r)})
		if err == nil {
			fmt.Fprintf(out, "%s: opened, %s\n", name, now.label())
		}
		return err
	}
	var has []string
	for _, l := range old.Labels {
		has = append(has, l.Name)
	}
	want := labels(has, now, r)
	if old.Title == title && old.Body == body && old.State == state && slices.Equal(has, want) {
		fmt.Fprintf(out, "%s: issue %d is right, %s\n", name, old.Number, now.label())
		return nil
	}
	one := fmt.Sprintf("%s/%d", issuesURL, old.Number)
	// Only these three are worth an email. First, so that it is never lost: if the edit then fails, it comes twice.
	if news := old.mark.status != now || old.mark.merged != m.merged; news && (now == needsYou || now == stopped || now == done) {
		say, _ := c.say(now, r)
		if err := send(ctx, "POST", one+"/comments", map[string]any{"body": say + " The text at the top of this issue has the details."}); err != nil {
			return err
		}
	}
	change := map[string]any{"title": title, "body": body, "labels": want}
	if old.State != state {
		change["state"] = state
		if reason != "" {
			change["state_reason"] = reason
		}
	}
	if err := send(ctx, "PATCH", one, change); err != nil {
		return err
	}
	fmt.Fprintf(out, "%s: updated issue %d, %s\n", name, old.Number, now.label())
	return nil
}

// labels are the issue's, with ours put right and everybody else's left alone.
func labels(has []string, now status, r Result) []string {
	known := r.Check == fails || len(r.Changes) > 0 // else the risk stays what it was
	risk := "risk: low"
	if r.high() {
		risk = "risk: high"
	}
	ours := []string{"stonekey", now.label()}
	if known {
		ours = append(ours, risk)
	}
	all := slices.DeleteFunc(slices.Clone(has), func(l string) bool {
		l = strings.ToLower(l)
		for _, s := range []status{needsYou, planned, rollingOut, stopped, done, noLongerComing} {
			if l == s.label() && s != now {
				return true
			}
		}
		return known && strings.HasPrefix(l, "risk: ") && l != risk
	})
	for _, l := range ours {
		if !slices.ContainsFunc(all, func(h string) bool { return strings.EqualFold(h, l) }) {
			all = append(all, l)
		}
	}
	return all
}

// say is the status in words, and what the team has to do.
func (c Change) say(now status, r Result) (what, do string) {
	const sent = " This issue follows when we next look at your repository."
	switch {
	case now == needsYou && r.Check == fails && c.State == merged:
		return "**Needs you:** this change is in, and your repository no longer passes our checks. What runs keeps running, but nothing new is delivered until this is fixed.",
			"Fix what the check says below, and merge that to your default branch." + sent
	case now == needsYou && r.Check == fails:
		return "**Needs you:** once this change is merged, your repository no longer passes our checks. Then nothing new is delivered, though what runs keeps running.",
			"Fix what the check says below, and merge that to your default branch, before this change is merged. It has no date yet." + sent
	case now == needsYou:
		return "**Needs you:** this change does something to your services that can go wrong.",
			"Look at the rows with a high risk. If one is a problem for you, say so on the pull request before it is merged. It has no date yet. If all is fine, do nothing."
	case now == planned:
		return "**Planned:** this change also changes your services a little.", "Nothing. It comes with the first delivery after it is merged, and has no date yet."
	case now == rollingOut:
		return "**Rolling out:** this change is merged. Your services get it with their next delivery.", "Nothing."
	case now == stopped:
		return "**Stopped:** the last delivery of your repository failed, so not all of your services have this change. What runs keeps running.",
			"Look at what it says below. If it is about your files, fix them and merge that. If it is a lock, the platform team takes it away."
	case now == done:
		return "**Done:** all your services were delivered with this change.", "Nothing. This doesn't say whether they started: Argo CD shows that."
	}
	return "**Withdrawn:** nothing changes for you.", "Nothing. " + c.why()
}

func (c Change) why() string {
	if c.Why != "" {
		return c.Why
	}
	return "The change no longer affects your services."
}

// text is the issue without its first line. What isn't ours is only ever in code, where GitHub reads no markup, mention or link.
func (c Change) text(ours string, now status, r Result) string {
	var s strings.Builder
	what, do := c.say(now, r)
	fmt.Fprintf(&s, "%s\n\n**The change:** %s, in [pull request %d](https://github.com/%s/pull/%d) of the platform.\n\n**What to do:** %s\n", what, code(c.Title, 150), c.Number, ours, c.Number, do)
	if now == needsYou && r.Check == fails {
		s.WriteString("\n### What the check says\n\n" + block(r.Why))
	}
	if now == stopped {
		s.WriteString("\n### What the delivery said\n\n" + block(strings.Split(c.Stopped, "\n")))
	}
	if len(r.Changes) > 0 && !now.final() {
		s.WriteString("\n### What changes for you\n\n| Service | Environment | Where | What changes | Risk |\n| --- | --- | --- | --- | --- |\n")
		for _, x := range r.Changes {
			service, risk := x.Service, "low"
			if service == "" {
				service = "all of them"
			}
			if x.High {
				risk = "**high**"
			}
			var texts []string
			for _, w := range x.What {
				texts = append(texts, code(w, mostChars))
			}
			fmt.Fprintf(&s, "| %s | %s | %s | %s | %s |\n", service, x.Environment, strings.Join(x.Where, ", "), strings.Join(texts, "<br>"), risk)
		}
		if r.More > 0 {
			fmt.Fprintf(&s, "\nAnd %d more.\n", r.More)
		}
	}
	if c.State == merged && !now.final() {
		s.WriteString("\n### Who has it\n\n| Service | Environment | Cluster | Has the change |\n| --- | --- | --- | --- |\n")
		for _, p := range c.Places {
			has := "not yet"
			if p.Has {
				has = "yes"
			}
			fmt.Fprintf(&s, "| %s | %s | %s | %s |\n", code(p.Service, 100), code(p.Environment, 100), code(p.Cluster, 100), has)
		}
	}
	s.WriteString("\n---\nStonekey, the platform, keeps this issue up to date, and closes it. It only shows what is happening: closing or editing it doesn't stop the change, and is undone.")
	return s.String()
}

// inert keeps a text on one line, without characters that can't be seen, and not too long.
func inert(s string, most int) string {
	text := []rune(strings.Map(func(r rune) rune {
		switch {
		case unicode.IsSpace(r):
			return ' '
		case !unicode.IsPrint(r):
			return -1
		}
		return r
	}, strings.ToValidUTF8(s, "")))
	if len(text) > most {
		text = append(text[:most-1], '…')
	}
	return strings.TrimRight(string(text), " ")
}

// code is a text in a code span, also in a table. Nothing in it can end either.
func code(s string, most int) string {
	s = strings.TrimSpace(strings.NewReplacer("`", "'", "|", "¦").Replace(inert(s, most)))
	if s == "" {
		return "-"
	}
	return "`" + s + "`"
}

// block is a code block. Every line is indented, so none can end it.
func block(lines []string) string {
	lines = shorten(lines)
	if len(lines) == 0 {
		lines = []string{"(nothing)"}
	}
	return "    " + strings.Join(lines, "\n    ") + "\n"
}

// shorten keeps the first lines that say something.
func shorten(lines []string) []string {
	all := []string{}
	for _, l := range lines {
		if l = inert(l, 300); l != "" && len(all) < 30 {
			all = append(all, l)
		}
	}
	return all
}

func send(ctx context.Context, method, url string, body any) error {
	text, err := json.Marshal(body)
	if err != nil {
		return err
	}
	_, err = ghWith(ctx, "", text, "-X", method, url, "--input", "-")
	return err
}
