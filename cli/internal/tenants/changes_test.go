package tenants

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"stonekey.xyz/cli/internal/render"
)

func gitIn(t *testing.T, dir string, args ...string) string {
	t.Helper()
	out, err := render.Git(t.Context(), dir, append([]string{"-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false"}, args...)...)
	if err != nil {
		t.Fatal(err)
	}
	return strings.TrimSpace(out)
}

// commit writes files and commits them. It returns the commit.
func commit(t *testing.T, dir, message string, files map[string]string) string {
	t.Helper()
	for name, text := range files {
		write(t, filepath.Join(dir, name), text)
	}
	gitIn(t, dir, "add", "-A")
	gitIn(t, dir, "commit", "-q", "--allow-empty", "-m", message)
	return gitIn(t, dir, "rev-parse", "HEAD")
}

func TestChanges(t *testing.T) {
	root, deploy := t.TempDir(), t.TempDir()
	gitIn(t, root, "init", "-q")
	chart := func(text string) map[string]string { return map[string]string{"charts/a.yaml": text} }
	start := commit(t, root, "feat: start (#1)", chart("1"))
	m2 := commit(t, root, "feat: delivered to one (#2)", chart("2"))
	m3 := commit(t, root, "feat: the chart (#3)", chart("3"))
	commit(t, root, "docs: nobody cares (#4)", map[string]string{"docs/a.md": "x"})
	m5 := commit(t, root, "feat: a mistake (#5)", chart("5"))
	commit(t, root, "fix: not that (#6)\n\nThis reverts commit "+m5+".", chart("6"))
	m7 := commit(t, root, "feat: one more mistake (#7)", nil)
	commit(t, root, "fix: undo (#8)\n\nReverts us/platform#7", nil)
	info := func(service, platform string) string {
		return fmt.Sprintf("service: %q\ncluster: { name: c1, environment: acceptance }\nplatform: { commit: %q }\n", service, platform)
	}
	const where = "clusters/kind/acceptance/eu/c1/a/shop/"
	write(t, filepath.Join(deploy, where, "api/RENDER_INFO"), info("api", m2[:7]))
	write(t, filepath.Join(deploy, where, "old/RENDER_INFO"), info("old", start[:7])) // gone from the repository, so it never gets anything

	// No longer wanted in development, where nothing holds it.
	write(t, filepath.Join(deploy, "clusters/kind/development/eu/c0/a/shop/api/RENDER_INFO"), strings.Replace(info("api", start[:7]), "c1, environment: acceptance", "c0, environment: development", 1))

	pull := func(title, state, commit, repo, labels string) string {
		return fmt.Sprintf(`{"title":%q,"state":%q,"merged":%t,"merge_commit_sha":%q,"merged_at":"2027-01-02T00:00:00Z","labels":[%s],"base":{"sha":"b"},"head":{"sha":"h","repo":{"full_name":%q}}}`,
			title, state, commit != "", commit, labels, repo)
	}
	const label, ours = `{"name":"announce"}`, "us/platform"
	mine := func(n int, state, status, login string) string {
		return fmt.Sprintf(`{"number":%d,"state":%q,"user":{"login":%q},"body":"<!-- stonekey change=%d repository=4 status=%s merged=false -->\nx"}`, n, state, login, n, status)
	}
	answers := map[string]string{
		"installation_repositories":                                          "a/shop\t4\tmain\tfalse\tfalse\na/new\t5\tmain\tfalse\tfalse\na/odd\t6\tmain\tfalse\tfalse\n",
		"repos_us_platform_issues_labels_announce_state_all_per_page_100":    `[{"number":2,"pull_request":{}},{"number":3,"pull_request":{}},{"number":20,"pull_request":{}},{"number":21,"pull_request":{}},{"number":22},{"number":24,"pull_request":{}}]`,
		"repos_us_platform_pulls_1":                                          pull("x", "closed", start, ours, ""),
		"repos_us_platform_pulls_2":                                          pull("x", "closed", m2, ours, label),
		"repos_us_platform_pulls_3":                                          pull("changed after the merge", "closed", m3, "stranger/platform", label),
		"repos_us_platform_pulls_5":                                          pull("x", "closed", m5, ours, ""),
		"repos_us_platform_pulls_6":                                          pull("x", "closed", gitIn(t, root, "rev-parse", "HEAD~2"), ours, ""),
		"repos_us_platform_pulls_7":                                          pull("x", "closed", m7, ours, ""),
		"repos_us_platform_pulls_20":                                         pull("feat: soon", "open", "", ours, label),
		"repos_us_platform_pulls_21":                                         pull("click here", "open", "", "stranger/platform", label),
		"repos_us_platform_pulls_24":                                         pull("x", "closed", "", ours, label),
		"repos_us_platform_pulls_25":                                         pull("click here", "open", "", "stranger/platform", ""),
		"repos_us_platform_compare_b...h_per_page_1":                         `{"merge_base_commit":{"sha":"base"}}`,
		"repos_a_shop_contents_.stonekey":                                    `[{"name":"api"}]`,
		"repos_a_shop_commits_main":                                          `{"sha":"s1"}`,
		"repos_a_new_commits_main":                                           `{"sha":"n1"}`,
		"repos_a_new_issues_state_all_per_page_100_creator_our-app_5Bbot_5D": `[]`,
		"repos_a_new_commits_n1_check-runs_check_name_stonekey_20deploy":     `{"check_runs":[]}`,
		"repos_a_shop_commits_s1_check-runs_check_name_stonekey_20deploy": `{"check_runs":[{"conclusion":"success","app":{"slug":"other"}},
			{"conclusion":"failure","completed_at":"2027-01-03T00:00:00Z","app":{"slug":"our-app"},"output":{"summary":"    api, acceptance: chart workload 0.2, platform abc\n    held: ask Dana\n\nRun the same"}}]}`,
		// 7 was followed, 24 is finished, 25 was written there by somebody, 26 doesn't exist, and 27 isn't ours.
		"repos_a_shop_issues_state_all_per_page_100_creator_our-app_5Bbot_5D": "[" + strings.Join([]string{mine(7, "open", "planned", "our-app[bot]"), mine(24, "closed", "withdrawn", "our-app[bot]"),
			mine(25, "closed", "planned", "our-app[bot]"), mine(26, "open", "planned", "our-app[bot]"), mine(27, "open", "planned", "our-app")}, ",") + "]",
	}
	dir := fakeGh(t, answers)
	var out, warn bytes.Buffer
	f := Follower{Finder: Finder{App: "our-app", Ours: ours}, Root: root, DeployDir: deploy, Token: "t", Warn: &warn}
	if err := f.Changes(t.Context(), &out); err != nil {
		t.Fatal(err)
	}
	var got []Change
	if err := json.Unmarshal(out.Bytes(), &got); err != nil {
		t.Fatal(err)
	}
	var said []string
	for _, c := range got {
		said = append(said, fmt.Sprintf("%s %d %s %q %t %s..%s has=%v stopped=%q", c.Repository, c.Number, c.State, c.Title, c.Announced, c.Before, c.After, c.Places[0].Has, c.Stopped))
		if len(c.Places) != 1 || c.SHA != "s1" || c.ID != "4" {
			t.Errorf("change %d: %+v", c.Number, c)
		}
	}
	// Not 2, which is delivered, not 5, which was taken back, not 21, which is a stranger's, and not 24.
	want := []string{
		`a/shop 3 merged "feat: the chart" true ` + m2 + ".." + m3 + ` has=false stopped="held: ask Dana"`,
		`a/shop 7 withdrawn "feat: one more mistake" false ` + gitIn(t, root, "rev-parse", m7+"^") + ".." + m7 + ` has=false stopped=""`,
		`a/shop 20 open "feat: soon" true base..h has=false stopped=""`,
		`a/shop 25 withdrawn "pull request 25" false .. has=false stopped=""`,
		`a/shop 6 merged "fix: not that" false ` + m5 + ".." + gitIn(t, root, "rev-parse", "HEAD~2") + ` has=false stopped="held: ask Dana"`,
	}
	if strings.Join(said, "\n") != strings.Join(want, "\n") {
		t.Errorf("found\n%s\nwant\n%s", strings.Join(said, "\n"), strings.Join(want, "\n"))
	}
	// Behind a lock it still counts, so 2 isn't delivered everywhere.
	write(t, filepath.Join(deploy, "clusters/kind/development/LOCK"), "ask Dana")
	out.Reset()
	if err := f.Changes(t.Context(), &out); err != nil || !strings.Contains(out.String(), `"number":2,`) || !strings.Contains(out.String(), `"cluster":"c0","has":false`) {
		t.Errorf("with a lock: %s, %v", out.String(), err)
	}
	// One that can't be read stops nobody else.
	for _, w := range []string{"::warning::a/odd: ", "::warning::change 26: "} {
		if !strings.Contains(warn.String(), w) {
			t.Errorf("no %s in %s", w, warn.String())
		}
	}
	// No list of what is announced is never an empty one.
	if err := os.Remove(filepath.Join(dir, "repos_us_platform_issues_labels_announce_state_all_per_page_100")); err != nil {
		t.Fatal(err)
	}
	if err := f.Changes(t.Context(), &out); err == nil {
		t.Error("no error without an answer")
	}
}

func TestCompare(t *testing.T) {
	root, tenant := t.TempDir(), t.TempDir()
	// A stand-in for the CLI: it renders what the platform's file says, and refuses what the file or the tenant says.
	program := `#!/bin/sh
platform="$2"; tenant="$5"; answer="$6"
[ "$REPOSITORY $REPOSITORY_ID $SOURCE_SHA $3 $4 $7" = "a/shop 7 s1 tenants check $answer.patch" ] || exit 1
echo "VERSION $(cat "$platform/platform.txt")" >>"` + tenant + `/asked"
if grep -q bad "$platform/platform.txt" "$tenant/values"; then printf 'failure\napi, acceptance: chart workload 0.2, platform abc\nerror: %s/x: bad\n' "$platform" >"$answer"; exit; fi
to="$DEPLOY_DIR/clusters/kind/acceptance/eu/c1/a/shop/api"; mkdir -p "$to"
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: { name: api }\ndata: { a: "%s" }\n' "$(cat "$platform/platform.txt")" >"$to/workload.yaml"
echo success >"$answer"
`
	for _, v := range []string{"v1.0.0", "v1.1.0"} {
		write(t, filepath.Join(root, "build/cli/stonekey-"+v), strings.ReplaceAll(program, "VERSION", v))
	}
	write(t, filepath.Join(root, ".gitignore"), "build/\n")
	gitIn(t, root, "init", "-q")
	at := func(platform, cli string) string {
		return commit(t, root, "x", map[string]string{"platform.txt": platform, "platform/render/cli-version": cli + "\n"})
	}
	one, same, two, bad := at("one", "v1.0.0"), at("one", "v1.0.0"), at("two", "v1.1.0"), at("bad", "v1.1.0")
	odd := at("one", "../../../bin/x")
	fixed := at("two", "v1.1.0")
	for name, tt := range map[string]struct {
		tenant        string
		state         state
		before, after string
		want, asked   string
	}{
		"nothing changes":       {"", open, one, same, `{"check":"pass","why":[],"changes":[],"more":0}`, "v1.0.0 one,v1.0.0 one"},
		"each side's own CLI":   {"", open, one, two, `{"check":"pass","why":[],"changes":[{"service":"api","environment":"acceptance","where":["c1"],"what":["ConfigMap: data.a changes"],"high":true}],"more":0}`, "v1.0.0 one,v1.1.0 two"},
		"it breaks them":        {"", open, one, bad, `{"check":"fail","why":["error: x: bad"],"changes":[],"more":0}`, "v1.0.0 one,v1.1.0 bad"},
		"put right since":       {"", merged, same, bad, `{"check":"pass","why":[],"changes":[{"service":"api","environment":"acceptance","where":["c1"],"what":["ConfigMap: data.a changes"],"high":true}],"more":0}`, "v1.0.0 one,v1.1.0 bad,v1.1.0 two"},
		"it puts them right":    {"", open, bad, fixed, `{"check":"pass","why":[],"changes":[],"more":0}`, "v1.1.0 bad,v1.1.0 two"},
		"broken all the time":   {"bad", open, one, two, `{"check":"unknown","why":[],"changes":[],"more":0}`, "v1.0.0 one,v1.1.0 two"},
		"not a version of ours": {"", open, one, odd, "", "v1.0.0 one"},
	} {
		t.Run(name, func(t *testing.T) {
			write(t, filepath.Join(tenant, "values"), tt.tenant)
			write(t, filepath.Join(tenant, "asked"), "")
			file := filepath.Join(t.TempDir(), "result.json")
			err := Compare(t.Context(), root, Change{Repository: "a/shop", ID: "7", SHA: "s1", State: tt.state, Before: tt.before, After: tt.after}, tenant, file)
			if (err == nil) != (tt.want != "") {
				t.Fatal(err)
			}
			got, _ := os.ReadFile(file)
			asked, _ := os.ReadFile(filepath.Join(tenant, "asked"))
			if string(got) != tt.want || strings.ReplaceAll(strings.TrimSpace(string(asked)), "\n", ",") != tt.asked {
				t.Errorf("says %s\nwant %s\nasked %s", got, tt.want, asked)
			}
			if err == nil {
				if _, err := readResult(file); err != nil {
					t.Errorf("can't be read again: %v", err)
				}
			}
		})
	}
	if trees := gitIn(t, root, "worktree", "list"); strings.Contains(trees, "\n") {
		t.Errorf("left behind: %s", trees)
	}
}
