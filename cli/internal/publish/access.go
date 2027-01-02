package publish

// Where Argo CD reads from, what it leaves out, whose images count, and who may sign in.

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"go.yaml.in/yaml/v3"

	"stonekey.xyz/cli/internal/render"
)

// trustLaptop makes kind clusters trust images signed by this machine too, next to our build on GitHub, if it has a key.
func (p *publisher) trustLaptop() error {
	key, err := os.ReadFile(filepath.Join(filepath.Dir(p.GitOpsDir), "signing", "cosign.pub"))
	if errors.Is(err, fs.ErrNotExist) || err == nil && len(key) == 0 {
		return nil
	} else if err != nil {
		return err
	}
	return p.edit("workload/policies/image-build.yaml", "", []string{"ImageValidatingPolicy", "NamespacedImageValidatingPolicy"}, func(d *yaml.Node) error {
		var laptop yaml.Node
		err := laptop.Encode(object{"name": "laptop", "cosign": object{
			"key": object{"data": strings.TrimRight(string(key), "\n")}, "ctlog": object{"insecureIgnoreTlog": true, "insecureIgnoreSCT": true}}})
		if err != nil {
			return err
		}
		attestors := get(d, "spec", "attestors")
		if attestors == nil {
			return errors.New("no attestors")
		}
		attestors.Content = slices.Insert(attestors.Content, 0, &laptop)
		for _, v := range items(d, "spec", "validations") {
			if e := get(v, "expression"); e != nil {
				e.Value = strings.ReplaceAll(e.Value, "[attestors", "[attestors.laptop, attestors")
			}
		}
		return set(d, true, "spec", "credentials", "allowInsecureRegistry")
	})
}

const rootApps = "hub/root-apps.yaml"

// sources says where Argo CD reads from, and whose images are trusted.
func (p *publisher) sources() error {
	// Only the buckets of its own environments, never another hub's.
	var buckets []object
	for _, c := range p.clusters {
		if dir := (object{"path": "clusters/" + c.Provider + "/" + c.Env + "/*/_buckets"}); !slices.ContainsFunc(buckets, func(b object) bool { return b["path"] == dir["path"] }) {
			buckets = append(buckets, dir)
		}
	}
	slices.SortFunc(buckets, func(a, b object) int { return strings.Compare(a["path"].(string), b["path"].(string)) })
	err := p.edit(rootApps, "buckets", []string{"ApplicationSet"}, func(d *yaml.Node) error {
		generators := items(d, "spec", "generators")
		if len(generators) == 0 {
			return errors.New("buckets has no generator")
		}
		return set(generators[0], buckets, "git", "directories")
	})
	if err != nil {
		return err
	}
	if err := p.edit(rootApps, "services", []string{"ApplicationSet"}, p.leaveOut); err != nil {
		return err
	}
	platform, err := render.PlatformRepository(p.Root)
	if err != nil {
		return err
	}
	// The same ApplicationSets once more, for the repository on GitHub (docs/platform/github-delivery.md).
	if p.GitHub {
		url := "https://github.com/" + platform + "-deploy"
		docs, err := p.docs(rootApps)
		if err != nil {
			return err
		}
		docs = slices.DeleteFunc(docs, func(d *yaml.Node) bool {
			return value(d, "kind") != "ApplicationSet" || value(d, "metadata", "name") == "platform-workload"
		})
		for _, d := range docs {
			if err := set(d, "github-"+value(d, "metadata", "name"), "metadata", "name"); err != nil {
				return err
			}
		}
		text, err := encode(docs)
		if err != nil {
			return err
		}
		p.stage["hub/from-github.yaml"] = strings.NewReplacer("${GITOPS_URL}", url, "--buckets--", "--github-buckets--", "--databases--", "--github-databases--").Replace(text)
		// Every project that reads the one repository reads the other too.
		err = p.edit(rootApps, "", []string{"AppProject"}, func(d *yaml.Node) error {
			if !slices.ContainsFunc(items(d, "spec", "sourceRepos"), func(r *yaml.Node) bool { return r.Value == "${GITOPS_URL}" }) {
				return nil
			}
			return add(d, url, "spec", "sourceRepos")
		})
		if err != nil {
			return err
		}
	}
	p.replace("${GITOPS_URL}", p.hub.Git)
	p.replace("${HUB}", p.hub.Name)
	p.replace("${BUILD_ISSUER}", render.BuildIssuer)
	p.replace("${BUILD_WORKFLOW}", render.BuildWorkflow(platform))
	return nil
}

var service = regexp.MustCompile(`^[a-z0-9-]+/[a-z0-9._-]+/[a-z0-9-]+$`)

// leaveOut makes the hub skip the folders of services that are switched off (docs/platform/where-a-service-runs.md). It then removes their pods.
// It looks for claims by themselves, so those and their data stay.
func (p *publisher) leaveOut(d *yaml.Node) error {
	for _, generator := range items(d, "spec", "generators") {
		for _, g := range items(generator, "matrix", "generators") {
			dirs := items(g, "git", "directories")
			if len(dirs) == 0 {
				continue
			}
			every, ok := strings.CutSuffix(value(dirs[0], "path"), "/*/*/*")
			if !ok {
				return errors.New("services: the first folder has to end in /*/*/*")
			}
			for _, off := range p.Off {
				if !service.MatchString(off) {
					return fmt.Errorf("SERVICES_OFF: '%s' must be <org>/<repo>/<service>, in lower case", off)
				}
				if err := add(g, object{"path": every + "/" + off, "exclude": true}, "git", "directories"); err != nil {
					return err
				}
			}
			return nil
		}
	}
	return errors.New("services: no folders to leave one out of")
}

var (
	clientID = regexp.MustCompile(`^[A-Za-z0-9._-]+$`)
	names    = regexp.MustCompile(`^[A-Za-z0-9-]+(,[A-Za-z0-9-]+)*$`)
)

// signIn adds real GitHub sign-in next to the made-up people, and the platform's own admins (local/scripts/github-sign-in.sh).
func (p *publisher) signIn() error {
	if p.ClientID == "" {
		return nil
	}
	if !clientID.MatchString(p.ClientID) {
		return errors.New("GITHUB_CLIENT_ID: not a client ID")
	}
	if !names.MatchString(p.Admins) {
		return errors.New("PLATFORM_ADMINS: want GitHub names, like alice,bob")
	}
	err := p.edit("hub/emulators/dex/dex.yaml", "", []string{"ConfigMap"}, func(d *yaml.Node) error {
		config := get(d, "data", "config.yaml")
		if config == nil {
			return nil
		}
		docs, err := parse(config.Value)
		if err != nil || len(docs) != 1 {
			return errors.Join(errors.New("config.yaml: not one YAML document"), err)
		}
		// With every organisation and team, as people's access comes from the names in CODEOWNERS.
		err = set(docs[0], []object{{"type": "github", "id": "github", "name": "GitHub", "config": object{
			"clientID": p.ClientID, "clientSecret": "$GITHUB_CLIENT_SECRET", "redirectURI": value(docs[0], "issuer") + "/callback",
			"loadAllGroups": true, "teamNameField": "slug"}}}, "connectors")
		if err != nil {
			return err
		}
		config.Value, err = encode(docs)
		return err
	})
	if err != nil {
		return err
	}
	for _, file := range []string{"telemetry/grafana.yaml", "telemetry/agents.yaml"} {
		if _, ok := p.stage[file]; !ok {
			continue
		}
		err := p.edit(file, "", []string{"Deployment"}, func(d *yaml.Node) error {
			for _, c := range items(d, "spec", "template", "spec", "containers") {
				if name := value(c, "name"); name != "workspaces" && name != "members" {
					continue
				}
				for _, e := range items(c, "env") {
					if value(e, "name") == "ADMINS" {
						get(e, "value").Value += "," + p.Admins
					}
				}
			}
			return nil
		})
		if err != nil {
			return err
		}
	}
	return p.edit("workload/traffic-map/proxy.yaml", "", []string{"Deployment"}, func(d *yaml.Node) error {
		containers := items(d, "spec", "template", "spec", "containers")
		if len(containers) == 0 {
			return errors.New("no containers")
		}
		for name := range strings.SplitSeq(p.Admins, ",") {
			if err := add(containers[0], "--allowed-group="+name, "args"); err != nil {
				return err
			}
		}
		return nil
	})
}
