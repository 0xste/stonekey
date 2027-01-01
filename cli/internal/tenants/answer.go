package tenants

import (
	"context"
	"fmt"
	"io"
	"os"
	"strings"

	"stonekey.xyz/cli/internal/render"
)

// Answer puts what Check wrote on the commit, through gh and its GH_TOKEN. url is where it ran.
func Answer(ctx context.Context, out io.Writer, c Commit, file, url string) error {
	text, err := os.ReadFile(file)
	if err != nil {
		return err
	}
	result, rest, _ := strings.Cut(strings.TrimRight(string(text), "\n"), "\n")
	title, conclusion := "", result
	switch {
	case result == failure:
		title = "Stopped: this would not be deployed"
	case result == held:
		title, conclusion = "Delivered, except what the platform holds back", failure
	case result != success:
		return fmt.Errorf("no result in %s", file)
	case !c.Main:
		title = "Ready to deploy"
	case strings.Contains("\n"+rest, "\n"+render.NotRemoved):
		title = "Delivered, but something that isn't asked for any more wasn't removed"
	default:
		title = "Delivered: running within a few minutes"
	}
	// Indented, so nothing a tenant wrote is read as markup. Also nothing that GitHub, but not we, would take for a new line.
	lines := strings.Split(rest, "\n")
	for i, line := range lines {
		lines[i] = "    " + inert(line, mostBytes*10)
	}
	summary := strings.Join(lines, "\n") + `

Run the same check yourself, with a checkout of Stonekey: ` + "`platform/render/validate.sh .stonekey/<service>`"
	page, err := gh(ctx, "repos/"+c.Repository+"/check-runs", "-f", "name="+checkName(c.Main), "-f", "head_sha="+c.SHA, "-f", "status=completed",
		"-f", "conclusion="+conclusion, "-f", "details_url="+url, "-f", "output[title]="+title, "-f", "output[summary]="+summary, "--jq", ".html_url")
	if err != nil {
		return err
	}
	_, err = io.WriteString(out, page)
	return err
}
