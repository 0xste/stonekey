package deliver

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/asn1"
	"encoding/json"
	"math/big"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// program puts a stand-in for a program first on the PATH.
func program(t *testing.T, name, script string) {
	t.Helper()
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, name), []byte("#!/bin/sh\n"+script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", dir+":"+os.Getenv("PATH"))
}

func TestUnhappy(t *testing.T) {
	d := scratch(t)
	commit := d.run(t, "rev-parse", "HEAD")
	d.put(t, "clusters/eks/acceptance/eu-west/acc/org/repo/api/claims/b.yaml", "x")
	app := func(component, cluster, service, sync, health, revision string) map[string]any {
		labels := map[string]string{"stonekey.xyz/component": component, "stonekey.xyz/cluster": cluster}
		if service != "" {
			labels["stonekey.xyz/service"] = service
		}
		return map[string]any{"metadata": map[string]any{"labels": labels},
			"status": map[string]any{"sync": map[string]any{"status": sync, "revision": revision}, "health": map[string]any{"status": health}}}
	}
	tests := map[string]struct {
		change  func(apps []map[string]any) []map[string]any
		service string
		err     string
	}{
		"all is well":    {err: ""},
		"not in Argo CD": {change: func(a []map[string]any) []map[string]any { return a[:3] }, err: "the claims of api on acc: not in Argo CD"},
		"no health yet": {change: func(a []map[string]any) []map[string]any {
			a[2] = app("service", "acc", "api", "Synced", "", commit)
			return a
		}, err: "api on acc: Synced, Unknown"},
		"an older commit": {change: func(a []map[string]any) []map[string]any {
			a[1] = app("tenant", "acc", "", "Synced", "Healthy", "")
			return a
		}, err: "its setup on acc: still on an older commit"},
		"one of two hubs": {change: func(a []map[string]any) []map[string]any {
			return append(a, app("hub-tenant", "hub2", "", "OutOfSync", "Healthy", commit))
		}, err: "its setup on the hub: OutOfSync, Healthy"},
		"another service's": {change: func(a []map[string]any) []map[string]any {
			return append(a, app("service", "acc", "web", "OutOfSync", "Degraded", commit))
		}},
		"runs nowhere": {service: "web", err: "web doesn't run in acceptance"},
	}
	for name, tt := range tests {
		t.Run(name, func(t *testing.T) {
			apps := []map[string]any{
				app("hub-tenant", "hub", "", "Synced", "Healthy", commit), app("tenant", "acc", "", "Synced", "Healthy", commit),
				app("service", "acc", "api", "Synced", "Healthy", commit), app("claims", "acc", "api", "Synced", "Healthy", commit),
			}
			if tt.change != nil {
				apps = tt.change(apps)
			}
			answer, err := json.Marshal(map[string]any{"items": apps})
			if err != nil {
				t.Fatal(err)
			}
			file := filepath.Join(t.TempDir(), "answer")
			if err := write(file, string(answer)); err != nil {
				t.Fatal(err)
			}
			program(t, "kubectl", "cat "+file)
			service := tt.service
			if service == "" {
				service = "api"
			}
			fails(t, d.unhappy(t.Context(), commit, service, "acceptance", ""), tt.err)
		})
	}
	program(t, "kubectl", "exit 1")
	fails(t, d.unhappy(t.Context(), commit, "api", "acceptance", ""), "no answer from Argo CD")
}

func TestRolloutRefuses(t *testing.T) {
	d := scratch(t)
	patch := filepath.Join(t.TempDir(), "patch")
	put := func(end, text string) {
		t.Helper()
		if err := write(patch+end, text); err != nil {
			t.Fatal(err)
		}
	}
	put(".service", "../x\n")
	fails(t, d.Rollout(t.Context(), patch), "not a service")
	put(".service", "api\n")
	put(".us-east", "")
	fails(t, d.Rollout(t.Context(), patch), "no patch for eu-west")
	put(".eu-west", "")
	fails(t, d.Rollout(t.Context(), patch), "")
	put(".refused", "production refused: x\n")
	fails(t, d.Rollout(t.Context(), patch), "nothing goes to production")
}

func TestDistrust(t *testing.T) {
	bundle := func(kind string) string {
		key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if err != nil {
			t.Fatal(err)
		}
		value, err := asn1.MarshalWithParams(kind, "utf8")
		if err != nil {
			t.Fatal(err)
		}
		c := &x509.Certificate{SerialNumber: big.NewInt(1), ExtraExtensions: []pkix.Extension{{Id: runner, Value: value}}}
		raw, err := x509.CreateCertificate(rand.Reader, c, c, key.Public(), key)
		if err != nil {
			t.Fatal(err)
		}
		text, err := json.Marshal(map[string]any{"verificationMaterial": map[string]any{"certificate": map[string]any{"rawBytes": raw}}})
		if err != nil {
			t.Fatal(err)
		}
		return string(text)
	}
	d := &Delivery{platform: "us/platform"}
	d.Repository = "Org/Repo"
	name := "x@sha256:" + strings.Repeat("a", 64)
	tests := map[string]struct{ image, bundle, verify, why string }{
		"ours":              {name, bundle("github-hosted"), "exit 0", ""},
		"their own machine": {name, bundle("self-hosted"), "exit 0", "is not signed by"},
		"a longer name":     {name, bundle("not-github-hosted"), "exit 0", "is not signed by"},
		"not verified":      {name, bundle("github-hosted"), "exit 1", "is not signed by"},
		"no certificate":    {name, "{}", "exit 0", "is not signed by"},
		"no signature":      {name, "", "exit 0", "has no signature we can read (none found)"},
		"a tag":             {"x:1", "", "exit 0", "has no digest"},
	}
	for n, tt := range tests {
		t.Run(n, func(t *testing.T) {
			file := filepath.Join(t.TempDir(), "bundles")
			if err := write(file, tt.bundle); err != nil {
				t.Fatal(err)
			}
			program(t, "cosign", "if [ $1 = download ]; then [ -s "+file+" ] || { echo none found >&2; exit 1; }; cat "+file+"; exit 0; fi\n"+tt.verify+"\n")
			why, err := d.distrust(t.Context(), tt.image)
			if err != nil || !strings.HasPrefix(why, tt.why) || (why == "") != (tt.why == "") {
				t.Errorf("says %q, %v, want %q", why, err, tt.why)
			}
		})
	}
}
