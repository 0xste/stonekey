package review

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestBetween(t *testing.T) {
	const tenant = prod + "_cluster/tenants/org--repo/_tenant.yaml"
	quota := "apiVersion: v1\nkind: ResourceQuota\nmetadata: { name: quota, namespace: org--repo }\nspec: { hard: { pods: \"5\" } }\n"
	web := strings.Replace(deploy, "/api/", "/web/", 1)
	before := map[string]string{prod + deploy: workload, other + deploy: workload, prod + web: workload, tenant: quota}
	with := func(change map[string]string) map[string]string {
		all := map[string]string{}
		for f, text := range before {
			all[f] = text
		}
		for f, text := range change {
			all[f] = text
		}
		return all
	}
	more, env := strings.Replace(workload, "replicas: 3", "replicas: 4", 1), strings.Replace(workload, `value: "1"`, `value: "a|b"`, 1)
	for name, tt := range map[string]struct {
		after map[string]string
		want  string
	}{
		"nothing":         {before, `null`},
		"only a restart":  {with(map[string]string{prod + deploy: strings.Replace(workload, "    spec:\n", "    metadata: { labels: { helm.sh/chart: x } }\n    spec:\n", 1)}), `null`},
		"in two places":   {with(map[string]string{prod + deploy: more, other + deploy: more}), `[{"service":"api","environment":"production","where":["eks-us","gke-eu"],"what":["copies: 3 → 4"],"high":false}]`},
		"more than that":  {with(map[string]string{prod + web: env}), `[{"service":"web","environment":"production","where":["eks-us"],"what":["variable A: 1 → a|b","pods restart, a new one before each old one goes"],"high":false}]`},
		"high risk first": {with(map[string]string{prod + deploy: more, tenant: strings.Replace(quota, "5", "4", 1), prod + web: workload}), `[{"service":"","environment":"production","where":["eks-us"],"what":["ResourceQuota: hard.pods changes"],"high":true},{"service":"api","environment":"production","where":["eks-us"],"what":["copies: 3 → 4"],"high":false}]`},
	} {
		t.Run(name, func(t *testing.T) {
			got, err := Between(folder(t, before), folder(t, tt.after))
			if err != nil {
				t.Fatal(err)
			}
			if text, _ := json.Marshal(got); string(text) != tt.want {
				t.Errorf("Between() = %s\nwant %s", text, tt.want)
			}
		})
	}
}

func TestServiceOf(t *testing.T) {
	for path, want := range map[string]string{
		"eks/production/us/c/org/repo/api/workload.yaml":         "api",
		"eks/production/us/c/org/repo/api/claims/a.yaml":         "api",
		"eks/production/us/c/_cluster/tenants/org--r/api.yaml":   "api",
		"eks/production/us/c/_cluster/tenants/o--r/_tenant.yaml": "",
		"eks/production/us/_buckets/a.yaml":                      "",
		"_hub/hub/tenants/org--r/_tenant.yaml":                   "",
		"_hub/hub/tenants/org--r/api/_owners.yaml":               "api",
		"_hub/hub/tenants/org--r/api/production/c.yaml":          "api",
	} {
		if got := serviceOf(strings.Split(path, "/")); got != want {
			t.Errorf("serviceOf(%s) = %q, want %q", path, got, want)
		}
	}
}

func TestBetweenHeaders(t *testing.T) {
	route := func(filters string) map[string]string {
		return map[string]string{prod + deploy: "apiVersion: gateway.networking.k8s.io/v1\nkind: HTTPRoute\nmetadata: { name: api }\nspec: { rules: [{ filters: [" + filters + "] }] }\n"}
	}
	region := "{ type: ResponseHeaderModifier, responseHeaderModifier: { set: [{ name: x-region, value: eu }] } }"
	caller := "{ type: RequestHeaderModifier, requestHeaderModifier: { set: [{ name: X-Forwarded-For, value: caller }] } }, "
	for name, tt := range map[string]struct {
		a, b, want string
		high       bool
	}{
		"added, before another": {region, caller + region, "header of a request X-Forwarded-For: nothing → caller", false},
		"gone":                  {caller + region, region, "header of a request X-Forwarded-For: caller → nothing", true},
		"another value":         {region, strings.Replace(region, "eu", "us", 1), "header of an answer x-region: eu → us", true},
		"a redirect":            {region, "{ type: RequestRedirect, requestRedirect: { hostname: example.com } }, " + region, "HTTPRoute: rules changes", true},
	} {
		t.Run(name, func(t *testing.T) {
			got, err := Between(folder(t, route(tt.a)), folder(t, route(tt.b)))
			if err != nil || len(got) != 1 {
				t.Fatalf("found %v, %v", got, err)
			}
			if what := strings.Join(got[0].What, "; "); what != tt.want || got[0].High != tt.high {
				t.Errorf("says %q, high %t", what, got[0].High)
			}
		})
	}
}
