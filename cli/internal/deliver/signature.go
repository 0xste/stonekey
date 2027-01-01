package deliver

import (
	"bytes"
	"cmp"
	"context"
	"crypto/x509"
	"encoding/asn1"
	"encoding/json"
	"fmt"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"stonekey.xyz/cli/internal/check"
)

// image is one that isn't ours to trust, and why.
type image struct {
	name, why  string
	production bool
}

// unsigned returns the images in changed workloads without a signature we trust. Not those on kind: its registry is on somebody's laptop.
func (d *Delivery) unsigned(ctx context.Context, changes []change) ([]image, error) {
	production := d.production("")
	used := map[image]bool{}
	for _, c := range changes {
		if c.deleted || filepath.Base(c.path) != "workload.yaml" || strings.HasPrefix(c.path, "clusters/kind/") {
			continue
		}
		names, err := check.Images(filepath.Join(d.GitOpsDir, c.path))
		if err != nil {
			return nil, err
		}
		for _, n := range names {
			used[image{name: n, production: matches(production, c.path)}] = true
		}
	}
	why := map[string]string{} // each is asked about once
	var bad []image
	for i := range used {
		if _, ok := why[i.name]; !ok {
			reason, err := d.distrust(ctx, i.name)
			if err != nil {
				return nil, err
			}
			why[i.name] = reason
		}
	}
	for _, i := range slices.SortedFunc(maps.Keys(used), func(a, b image) int { return cmp.Compare(a.name, b.name) }) {
		if i.why = why[i.name]; i.why != "" {
			bad = append(bad, i)
		}
	}
	return bad, nil
}

var withDigest = regexp.MustCompile(`^[^@]+@sha256:([a-f0-9]{64})$`)

// distrust says why an image isn't to be trusted, or nothing. It has to be built from this tenant's repository or the platform's own, by our
// build workflow on main, on GitHub's own machines. One signature has to prove all of it, so each is checked by itself and its machine read
// from its own certificate: a tenant can run our workflow on a machine it controls, and Cosign has no option for that.
func (d *Delivery) distrust(ctx context.Context, name string) (string, error) {
	digest := withDigest.FindStringSubmatch(name)
	if digest == nil {
		return "has no digest", nil
	}
	var stderr bytes.Buffer
	download := exec.CommandContext(ctx, "cosign", "download", "signature", name)
	download.Stderr = &stderr
	all, err := download.Output()
	if err != nil {
		lines := strings.Split(strings.TrimSpace(stderr.String()), "\n")
		return fmt.Sprintf("has no signature we can read (%s)", cmp.Or(lines[len(lines)-1], err.Error())), nil
	}
	tmp, err := os.MkdirTemp("", "stonekey-signature-")
	if err != nil {
		return "", err
	}
	defer os.RemoveAll(tmp)
	file := filepath.Join(tmp, "bundle")
	for bundle := range bytes.Lines(all) {
		if err := os.WriteFile(file, bundle, 0o600); err != nil {
			return "", err
		}
		for _, repository := range []string{d.Repository, d.platform} {
			verify := exec.CommandContext(ctx, "cosign", "verify-blob-attestation", "--bundle", file, "--type", "https://sigstore.dev/cosign/sign/v1",
				"--digest", digest[1], "--digestAlg", "sha256", "--certificate-oidc-issuer", "https://token.actions.githubusercontent.com",
				"--certificate-identity", "https://github.com/"+d.platform+"/.github/workflows/build.yml@refs/heads/main",
				"--certificate-github-workflow-repository", repository)
			if verify.Run() == nil && machine(bundle) == "github-hosted" {
				return "", nil
			}
		}
	}
	return "is not signed by the platform's build of " + d.Repository, nil
}

// runner is where a certificate of Sigstore says which kind of machine ran the workflow.
var runner = asn1.ObjectIdentifier{1, 3, 6, 1, 4, 1, 57264, 1, 11}

// machine is the kind of machine in a bundle's certificate, or nothing.
func machine(bundle []byte) string {
	var b struct {
		VerificationMaterial struct {
			Certificate struct{ RawBytes []byte }
		}
	}
	if json.Unmarshal(bundle, &b) != nil {
		return ""
	}
	c, err := x509.ParseCertificate(b.VerificationMaterial.Certificate.RawBytes)
	if err != nil {
		return ""
	}
	for _, e := range c.Extensions {
		var kind string
		if e.Id.Equal(runner) {
			if rest, err := asn1.Unmarshal(e.Value, &kind); err == nil && len(rest) == 0 {
				return kind
			}
			return ""
		}
	}
	return ""
}
