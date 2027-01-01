package tenants

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"stonekey.xyz/cli/internal/render"
)

// The suite in platform/render/tests/tenants.bats runs all of it on a real service. These cover our own parts.

func write(t *testing.T, file, text string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(file), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(file, []byte(text), 0o755); err != nil {
		t.Fatal(err)
	}
}

// fakeGh answers gh from files that are named after the address, with _ for what can't be in a name. It keeps what it was asked in "asked".
func fakeGh(t *testing.T, answers map[string]string) (dir string) {
	t.Helper()
	dir = t.TempDir()
	for name, text := range answers {
		write(t, filepath.Join(dir, name), text)
	}
	write(t, filepath.Join(dir, "gh"), `#!/bin/sh
printf '%s\n' "$@" >>"`+dir+`/asked"
[ "$2" = --paginate ] && shift
f="`+dir+`/$(echo "$2" | tr '/?=&%' '_____')"
[ -f "$f" ] || { echo "no answer for $2" >&2; exit 1; }
cat "$f"
`)
	t.Setenv("PATH", dir+":"+os.Getenv("PATH"))
	return dir
}

func TestFind(t *testing.T) {
	const branches, checks = "_branches_per_page_100", "_check-runs_check_name_stonekey"
	answers := map[string]string{
		"installation_repositories":                      "a/old\t1\tmain\ttrue\tfalse\na/secret\t2\tmain\tfalse\ttrue\nus/platform\t3\tmain\tfalse\tfalse\na/shop\t4\ttrunk\tfalse\tfalse\na/web\t5\tmain\tfalse\tfalse\n",
		"repos_a_shop" + branches:                        "s1\tcopy\ns2\tfix\ns1\ttrunk\ns3\tdone\n",
		"repos_a_shop_commits_s1" + checks + "_20deploy": "",
		"repos_a_shop_commits_s2" + checks:               "stonekey\tsomebody-else\n",
		"repos_a_shop_commits_s3" + checks:               "stonekey\tour-app\n",
		"repos_a_web" + branches:                         "w1\tmain\n",
		"repos_a_web_commits_w1" + checks + "_20deploy":  "stonekey deploy\tour-app\n",
	}
	shop := `{"repository":"a/shop","id":"4","sha":"s1","main":true}`
	fix := `{"repository":"a/shop","id":"4","sha":"s2","main":false}`
	web := `{"repository":"a/web","id":"5","sha":"w1","main":true}`
	for name, tt := range map[string]struct {
		f    Finder
		want string
	}{
		"new":   {Finder{App: "our-app", Ours: "us/platform"}, "[" + shop + "," + fix + "]\n"},
		"again": {Finder{App: "our-app", Ours: "us/platform", Again: true}, "[" + shop + "," + web + "," + fix + "]\n"},
	} {
		t.Run(name, func(t *testing.T) {
			fakeGh(t, answers)
			var b bytes.Buffer
			if err := tt.f.Find(t.Context(), &b); err != nil || b.String() != tt.want {
				t.Errorf("found %s, %v, want %s", b.String(), err, tt.want)
			}
		})
	}
	// A missing answer is never an empty list: it is said, and the others are still found. Here, for the private one.
	fakeGh(t, answers)
	var b, warn bytes.Buffer
	if err := (Finder{App: "our-app", Ours: "us/platform", Private: true, Warn: &warn}).Find(t.Context(), &b); err != nil || b.String() != "["+shop+","+fix+"]\n" {
		t.Errorf("found %s, %v", b.String(), err)
	}
	if !strings.HasPrefix(warn.String(), "::warning::a/secret: ") || strings.Count(warn.String(), "\n") != 1 {
		t.Errorf("warned %q", warn.String())
	}
	// When none can be read, it isn't the repository.
	fakeGh(t, map[string]string{"installation_repositories": "a/shop\t4\ttrunk\tfalse\tfalse\n"})
	if err := (Finder{App: "our-app", Ours: "us/platform"}).Find(t.Context(), &bytes.Buffer{}); err == nil {
		t.Error("no error without any answer")
	}
}

func TestFindManyBranches(t *testing.T) {
	answers := map[string]string{
		"installation_repositories":                                      "a/many\t1\tmain\tfalse\tfalse\na/web\t2\tmain\tfalse\tfalse\n",
		"repos_a_web_branches_per_page_100":                              "w1\tfix\n",
		"repos_a_web_commits_w1_check-runs_check_name_stonekey":          "",
		"repos_a_many_commits_m_check-runs_check_name_stonekey_20deploy": "",
	}
	var branches strings.Builder
	for i := range 150 {
		fmt.Fprintf(&branches, "s%d\tb%d\n", i, i)
		answers[fmt.Sprintf("repos_a_many_commits_s%d_check-runs_check_name_stonekey", i)] = ""
	}
	answers["repos_a_many_branches_per_page_100"] = branches.String() + "m\tmain\n"
	dir := fakeGh(t, answers)
	var b, warn bytes.Buffer
	if err := (Finder{App: "our-app", Ours: "us/platform", Warn: &warn}).Find(t.Context(), &b); err != nil {
		t.Fatal(err)
	}
	var got []Commit
	if err := json.Unmarshal(b.Bytes(), &got); err != nil {
		t.Fatal(err)
	}
	if len(got) != mostUnanswered+2 || got[0].SHA != "m" || got[len(got)-1].SHA != "w1" {
		t.Errorf("found %v", got)
	}
	if want := "::warning::a/many: 51 of its 151 branches aren't checked\n"; warn.String() != want {
		t.Errorf("warned %q, want %q", warn.String(), want)
	}
	asked, err := os.ReadFile(filepath.Join(dir, "asked"))
	if n := strings.Count(string(asked), "/check-runs?"); err != nil || n != mostUnanswered+2 {
		t.Errorf("asked GitHub about %d commits, %v", n, err)
	}
}

// A repository that takes too long still gets an answer.
func TestCheckTakesTooLong(t *testing.T) {
	was := patience
	patience = 0
	defer func() { patience = was }()
	repo, answer := t.TempDir(), filepath.Join(t.TempDir(), "answer")
	write(t, repo+"/.stonekey/api/values.yaml", "")
	if err := Check(t.Context(), render.Options{}, repo, answer, ""); err != nil {
		t.Fatal(err)
	}
	if text, err := os.ReadFile(answer); err != nil || !strings.HasPrefix(string(text), "failure\nerror: checking this repository takes longer than") {
		t.Errorf("says %q, %v", text, err)
	}
}

func TestServices(t *testing.T) {
	link := func(file string) func(t *testing.T, repo string) {
		return func(t *testing.T, repo string) {
			if err := os.MkdirAll(filepath.Dir(filepath.Join(repo, file)), 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink("/etc", filepath.Join(repo, file)); err != nil {
				t.Fatal(err)
			}
		}
	}
	for name, tt := range map[string]struct {
		change func(t *testing.T, repo string)
		want   []string
		err    string
	}{
		"two":                 {func(t *testing.T, repo string) { write(t, repo+"/.stonekey/web/values.yaml", "") }, []string{"api", "web"}, ""},
		"only folders":        {func(t *testing.T, repo string) { write(t, repo+"/.stonekey/README.md", "") }, []string{"api"}, ""},
		"a link of their own": {link("src/x"), []string{"api"}, ""},
		"a service":           {link(".stonekey/web"), nil, "can't be symlinks"},
		"a values file":       {link(".stonekey/api/production/values.yaml"), nil, "can't be symlinks"},
		"the owners":          {link("docs/CODEOWNERS"), nil, "can't be symlinks"},
		"their folder":        {link(".github"), nil, "can't be symlinks"},
		"too many": {func(t *testing.T, repo string) {
			for i := range mostServices {
				write(t, fmt.Sprintf("%s/.stonekey/s%d/values.yaml", repo, i), "")
			}
		}, nil, "51 services in this repository, and it can have 50"},
		"none": {func(t *testing.T, repo string) {
			if err := os.RemoveAll(repo + "/.stonekey"); err != nil {
				t.Fatal(err)
			}
		}, nil, "no service in this repository"},
	} {
		t.Run(name, func(t *testing.T) {
			c := checker{repo: t.TempDir()}
			write(t, c.repo+"/.stonekey/api/values.yaml", "")
			tt.change(t, c.repo)
			got, err := c.services()
			if !slices.Equal(got, tt.want) || (err == nil) != (tt.err == "") || err != nil && !strings.Contains(err.Error(), tt.err) {
				t.Errorf("found %v, %v", got, err)
			}
		})
	}
}

func TestWhatItSays(t *testing.T) {
	log := "\x1b[90m3:32PM\x1b[0m \x1b[32mINF\x1b[0m no leaks found\n" +
		"rendered kind/acceptance/eu/acc/a/shop/api (local, global) with chart workload 0.2.2, platform abc\n" +
		"rendered eks/production/eu/prod/a/shop/api (eks, global) with chart workload 0.2.2, platform abc\n" +
		"note: nothing much\nSummary: 5 resources\nvalid: nothing was deployed\n\nerror: /repo/.stonekey/api: wrong\nerror: /repo/.stonekey/api: wrong\n" + strings.Repeat("é", 400) + "\n"
	version := "api, acceptance: chart workload 0.2.2, platform abc\n"
	rest := "error: .stonekey/api: wrong\n" + strings.Repeat("é", 250) + "\n"
	for name, tt := range map[string]struct {
		c    checker
		gone []string
		want string
	}{
		"a check":    {checker{}, nil, "success\n" + version + "api, production: chart workload 0.2.2, platform abc\n" + rest},
		"a delivery": {checker{patch: "x"}, []string{"old", "web"}, "success\nnot removed: old, web. No longer in this repository: ask the platform to remove it\n" + version + "production: checked, but not delivered from GitHub yet\n" + rest},
		"held":       {checker{held: true}, nil, "held\n" + version + "api, production: chart workload 0.2.2, platform abc\n" + rest},
	} {
		t.Run(name, func(t *testing.T) {
			tt.c.repo = "/repo"
			if got := tt.c.answer(log, tt.gone); got != tt.want {
				t.Errorf("says %q, want %q", got, tt.want)
			}
		})
	}
}

func TestAnswer(t *testing.T) {
	for name, tt := range map[string]struct {
		main              bool
		text, title, name string
	}{
		"ready":       {false, "success\n", "Ready to deploy", "stonekey"},
		"delivered":   {true, "success\napi, acceptance: x\n", "Delivered: running within a few minutes", "stonekey deploy"},
		"not removed": {true, "success\nnot removed: old. x\n", "Delivered, but something that isn't asked for any more wasn't removed", "stonekey deploy"},
		"stopped":     {true, "failure\n# no heading\n", "Stopped: this would not be deployed", "stonekey deploy"},
		"held":        {true, "held\nheld: ask Dana\n", "Delivered, except what the platform holds back", "stonekey deploy"},
		"nonsense":    {true, "yes\n", "", ""},
	} {
		t.Run(name, func(t *testing.T) {
			dir := fakeGh(t, map[string]string{"repos_a_shop_check-runs": "https://example.com/1\n"})
			file := filepath.Join(dir, "answer")
			write(t, file, tt.text)
			var b bytes.Buffer
			err := Answer(t.Context(), &b, Commit{Repository: "a/shop", SHA: "s1", Main: tt.main}, file, "https://example.com/run")
			asked, _ := os.ReadFile(filepath.Join(dir, "asked"))
			if tt.title == "" {
				if err == nil || len(asked) > 0 {
					t.Errorf("sent %s, %v", asked, err)
				}
				return
			}
			_, rest, _ := strings.Cut(strings.TrimSuffix(tt.text, "\n"), "\n")
			for _, want := range []string{"output[title]=" + tt.title + "\n", "name=" + tt.name + "\n", "head_sha=s1\n", "output[summary]=    " + rest + "\n"} {
				if !strings.Contains(string(asked), want) {
					t.Errorf("sent %s without %q", asked, want)
				}
			}
			if conclusion := "conclusion=success\n"; strings.Contains(string(asked), conclusion) != strings.HasPrefix(tt.text, "success") {
				t.Errorf("sent %s", asked)
			}
			if err != nil || b.String() != "https://example.com/1\n" {
				t.Errorf("said %q, %v", b.String(), err)
			}
		})
	}
}

// What GitHub reads as a new line, and we don't, would end the block that keeps a tenant's text from being read as markup.
func TestAnswerStaysInItsBlock(t *testing.T) {
	dir := fakeGh(t, map[string]string{"repos_a_shop_check-runs": "x\n"})
	file := filepath.Join(dir, "answer")
	write(t, file, "failure\na\r# b\u2028# c\v# d\n")
	if err := Answer(t.Context(), &bytes.Buffer{}, Commit{Repository: "a/shop", SHA: "s1"}, file, "u"); err != nil {
		t.Fatal(err)
	}
	if asked, err := os.ReadFile(filepath.Join(dir, "asked")); err != nil || !strings.Contains(string(asked), "output[summary]=    a # b # c # d\n") {
		t.Errorf("sent %q, %v", asked, err)
	}
}
