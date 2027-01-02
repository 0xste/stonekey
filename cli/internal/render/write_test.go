package render

import (
	"bytes"
	"errors"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"
)

const acceptance = "clusters/kind/acceptance/eu-central/kind-acc/"

// run renders the service into dir, as the command does in a larger repository.
func run(t *testing.T, r *renderer, dir string) (said string, err error) {
	t.Helper()
	var b bytes.Buffer
	o := r.Options
	o.GitOpsDir, o.Monorepo, o.TargetsDir, o.Stdout, o.Stderr = dir, true, filepath.Join(r.Root, "platform", "targets"), io.Discard, &b
	err = Run(t.Context(), o)
	return b.String(), err
}

func files(t *testing.T, dir string) tree {
	t.Helper()
	got, err := readTree(dir)
	if err != nil {
		t.Fatal(err)
	}
	return got
}

// With Helm and the platform's real chart.
func TestRun(t *testing.T) {
	const image = "image: { name: api, tag: x }\n"
	dir := filepath.Join(t.TempDir(), "gitops")
	r := testRenderer(t, map[string]string{"values.yaml": image + "placement: { providers: [kind] }", "acceptance/values.yaml": "", "claims/b.yaml": bucket})
	_, err := run(t, r, dir)
	fails(t, err, "")
	first := files(t, dir)
	want := []string{
		"clusters/_hub/hub/tenants/team--shop/_tenant.yaml",
		acceptance + "_cluster/tenants/team--shop/_tenant.yaml", acceptance + "_cluster/tenants/team--shop/api.yaml",
		acceptance + "team/shop/api/RENDER_INFO", acceptance + "team/shop/api/claims/b.yaml", acceptance + "team/shop/api/workload.yaml",
		"clusters/kind/acceptance/eu-central/_buckets/" + BucketID("kind", "acceptance", "eu-central", "team--shop", "assets") + ".yaml",
	}
	slices.Sort(want)
	if !slices.Equal(first.paths(), want) {
		t.Fatalf("Run() wrote\n%s\nwant\n%s", strings.Join(first.paths(), "\n"), strings.Join(want, "\n"))
	}

	// The claim goes, and with it the rule that opened the way to the bucket. The bucket itself stays, marked once.
	if err := os.Remove(filepath.Join(r.ServiceDir, "claims", "b.yaml")); err != nil {
		t.Fatal(err)
	}
	_, err = run(t, r, dir)
	fails(t, err, "")
	marked := files(t, dir)
	if len(marked) != 5 || exists(filepath.Join(dir, acceptance, "team/shop/api/claims")) {
		t.Errorf("after removing the claim: %v", marked.paths())
	}
	stored := marked.match("clusters/kind/acceptance/eu-central/_buckets/*.yaml")[0]
	claimed, err := decodeAll[claim](first[stored])
	fails(t, err, "")
	left, err := decodeAll[claim](marked[stored])
	fails(t, err, "")
	if left[0].Metadata.Annotations["stonekey.xyz/unclaimed"] != "true" {
		t.Errorf("no mark:\n%s", marked[stored])
	}
	left[0].Metadata.Annotations = nil
	if !reflect.DeepEqual(left, claimed) {
		t.Errorf("more than the mark changed:\n%s", marked[stored])
	}
	_, err = run(t, r, dir)
	fails(t, err, "")
	if got := files(t, dir); got[stored] != marked[stored] {
		t.Errorf("rendered again:\n%s", got[stored])
	}

	// It comes back: the same file as at first.
	if err := writeFile(filepath.Join(r.ServiceDir, "claims", "b.yaml"), bucket); err != nil {
		t.Fatal(err)
	}
	_, err = run(t, r, dir)
	fails(t, err, "")
	if got := files(t, dir); got[stored] != first[stored] {
		t.Errorf("claimed again:\n%s\nwant\n%s", got[stored], first[stored])
	}

	// A mistake changes nothing.
	before := files(t, dir)
	if err := writeFile(filepath.Join(r.ServiceDir, "acceptance", "values.yaml"), "placement: { regions: [moon], regionalUnlock: x }"); err != nil {
		t.Fatal(err)
	}
	_, err = run(t, r, dir)
	fails(t, err, "'moon'")
	if got := files(t, dir); len(got) != len(before) || got[want[0]] != before[want[0]] {
		t.Errorf("a failed render changed files: %v", got.paths())
	}
}

// Where a service doesn't ask to run any more it keeps running, unchanged, and the team hears it.
func TestRunTakenAway(t *testing.T) {
	dir := t.TempDir()
	r := testRenderer(t, map[string]string{"values.yaml": "image: { name: api, tag: x }\nplacement: { providers: [kind] }", "acceptance/values.yaml": "", "development/values.yaml": ""})
	_, err := run(t, r, dir)
	fails(t, err, "")
	before := files(t, dir)
	if err := os.RemoveAll(filepath.Join(r.ServiceDir, "acceptance")); err != nil {
		t.Fatal(err)
	}
	said, err := run(t, r, dir)
	fails(t, err, "")
	if !strings.Contains(said, "not removed: api, acceptance on kind") {
		t.Errorf("Run() said %q", said)
	}
	after := files(t, dir)
	for _, p := range before.paths() {
		if strings.Contains(p, "/acceptance/") && after[p] != before[p] {
			t.Errorf("%s changed", p)
		}
	}
}

// A LOCK holds the whole environment, and nothing else.
func TestRunLocked(t *testing.T) {
	dir := t.TempDir()
	r := testRenderer(t, map[string]string{"values.yaml": "image: { name: api, tag: x }\nplacement: { providers: [kind] }", "acceptance/values.yaml": "", "production/values.yaml": ""})
	_, err := run(t, r, dir)
	fails(t, err, "")
	lock := "clusters/kind/production/us-east/LOCK"
	if err := writeFile(filepath.Join(dir, lock), "outage in us-east\n"); err != nil {
		t.Fatal(err)
	}
	if err := writeFile(filepath.Join(r.ServiceDir, "values.yaml"), "image: { name: api, tag: new }\nplacement: { providers: [kind] }"); err != nil {
		t.Fatal(err)
	}
	_, err = run(t, r, dir)
	var held *HeldError
	if !errors.As(err, &held) || !slices.Equal(held.Locks, []string{"production held: locked at " + lock + " (outage in us-east)"}) {
		t.Fatalf("Run() = %v, want production held", err)
	}
	for p, text := range files(t, dir) {
		if path, isNew := filepath.Base(p), strings.Contains(text, ":new"); path == "workload.yaml" && isNew != strings.Contains(p, "/acceptance/") {
			t.Errorf("%s has the new image: %v", p, isNew)
		}
	}
}

// A tenant without services left loses its setup, but one with a repository ID keeps its name.
func TestDropUnused(t *testing.T) {
	r := testRenderer(t, nil)
	setup := acceptance + "_cluster/tenants/"
	hub := "clusters/_hub/hub/tenants/"
	next := tree{
		acceptance + "team/shop/api/workload.yaml": "", setup + "team--shop/_tenant.yaml": "", setup + "team--gone/_tenant.yaml": "",
		hub + "team--shop/_tenant.yaml": "", hub + "team--gone/_tenant.yaml": "", hub + "team--old/_tenant.yaml": "    stonekey.xyz/repository-id: \"9\"\n",
	}
	dropUnusedOnClusters(next)
	r.dropUnusedOnHubs(next)
	want := []string{hub + "team--old/_tenant.yaml", hub + "team--shop/_tenant.yaml", setup + "team--shop/_tenant.yaml", acceptance + "team/shop/api/workload.yaml"}
	slices.Sort(want)
	if !slices.Equal(next.paths(), want) {
		t.Errorf("left: %v, want %v", next.paths(), want)
	}
}
