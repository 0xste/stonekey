package review

import (
	"fmt"
	"regexp"
	"strings"

	"stonekey.xyz/cli/internal/render"
)

type risk int

const (
	none risk = iota
	low
	high
)

func (r risk) String() string { return [...]string{"None", "Low", "**High**"}[r] }

// rule says how risky a changed value is. What no rule knows is a high risk. So a gap here asks one time too often, and never hides anything.
type rule struct {
	kind string // empty: any
	path *regexp.Regexp
	risk func(old, new any) risk
	name string
}

const header = `\.spec\.rules\[[0-9]+\]\.filters\[%sHeaderModifier\]\.[a-z]+HeaderModifier\.set\[([^]]+)\]\.value`

const container = `\.spec\.template\.spec\.containers\[[^]]+\]`

var rules = []rule{
	{"Deployment", whole(`\.spec\.replicas`), copies, "copies"},
	{"Deployment", whole(container + `\.image`), always(low), "image"},
	{"Deployment", whole(container + `\.env\[([^]]+)\]\..*`), always(low), "variable"},
	{"Deployment", whole(container + `\.resources\.requests\.(cpu|memory)`), always(low), "requested"},
	{"Deployment", whole(container + `\.resources\.limits\.memory`), notLess, "memory limit"},
	{"HorizontalPodAutoscaler", whole(`\.spec\.(min|max)Replicas`), copies, "autoscaling"},
	{"HTTPRoute", whole(fmt.Sprintf(header, "Request")), added, "header of a request"},
	{"HTTPRoute", whole(fmt.Sprintf(header, "Response")), added, "header of an answer"},
	{"HTTPRoute", whole(`\.spec\.rules\[[0-9]+\]\.filters\[(?:Request|Response)HeaderModifier\]\.(?:type|[a-z]+HeaderModifier\.set\[[^]]+\]\.name)`), always(none), ""}, // goes with the value
	{"StoredBucket", whole(`\.metadata\.annotations\.stonekey\.xyz/unclaimed`), always(high), "bucket without a claim"},
	{"StoredPostgres", whole(`\.metadata\.annotations\.stonekey\.xyz/unclaimed`), always(high), "database without a claim"},
	// Only what nothing acts on. Others can matter: a namespace's security level is a label too.
	{"", whole(`(?:\.spec\.template)?\.metadata\.labels\.(?:helm\.sh/chart|app\.kubernetes\.io/version)`), always(none), "version label"},
}

func whole(pattern string) *regexp.Regexp { return regexp.MustCompile(`^(?:` + pattern + `)$`) }

func always(r risk) func(old, new any) risk { return func(any, any) risk { return r } }

// copies may grow, or go down to half, as long as two are left.
func copies(old, new any) risk {
	a, before := old.(int)
	b, after := new.(int)
	if before && after && (b >= a || b >= 2 && b*2 >= a) {
		return low
	}
	return high
}

// added is for what wasn't there. Changed or gone, somebody may miss it.
func added(old, new any) risk {
	if old == nil && new != nil {
		return low
	}
	return high
}

func notLess(old, new any) risk {
	a, err := render.Amount(fmt.Sprint(old))
	if err != nil {
		return high
	}
	if b, err := render.Amount(fmt.Sprint(new)); err != nil || b < a {
		return high
	}
	return low
}

var inList = regexp.MustCompile(`\[[0-9]+\].*`)

// judge returns the risk of a changed value and how to say it. An empty text isn't worth saying.
func judge(kind, path string, old, new any) (risk, string) {
	for _, r := range rules {
		m := r.path.FindStringSubmatch(path)
		if m == nil || r.kind != "" && r.kind != kind {
			continue
		}
		found := r.risk(old, new)
		if found == none {
			return none, ""
		}
		return found, fmt.Sprintf("%s: %s → %s", plain(strings.Join(append([]string{r.name}, m[1:]...), " ")), shown(old), shown(new))
	}
	// Name the part. The values are in the details.
	part := strings.TrimPrefix(strings.TrimPrefix(inList.ReplaceAllString(path, ""), ".spec.template"), ".spec")
	return high, fmt.Sprintf("%s: `%s` changes", kind, plain(strings.Trim(part, ".")))
}

func shown(v any) string {
	if v == nil {
		return "nothing"
	}
	text := []rune(fmt.Sprint(v))
	if len(text) > 60 {
		return "`" + plain(string(text[:28])+"…"+string(text[len(text)-28:])) + "`"
	}
	return "`" + plain(string(text)) + "`"
}

// plain keeps a team's text in its place in the table.
func plain(s string) string {
	return strings.NewReplacer("|", `\|`, "`", "'", "\n", " ", "\r", " ").Replace(s)
}
