package render

import (
	"fmt"
	"net/netip"
	"path"
	"regexp"
	"strconv"
	"strings"
)

// private addresses could be the platform's own, or the cloud's metadata.
// shortcut: IPv4 only, like the clusters. Add the private IPv6 ranges before turning IPv6 on.
var private = []netip.Prefix{
	netip.MustParsePrefix("0.0.0.0/8"), netip.MustParsePrefix("10.0.0.0/8"), netip.MustParsePrefix("100.64.0.0/10"), netip.MustParsePrefix("127.0.0.0/8"),
	netip.MustParsePrefix("169.254.0.0/16"), netip.MustParsePrefix("172.16.0.0/12"), netip.MustParsePrefix("192.168.0.0/16"), netip.MustParsePrefix("224.0.0.0/3"),
}

var (
	publicName = regexp.MustCompile(`^([a-z0-9]([-a-z0-9]*[a-z0-9])?\.)+[a-z]([-a-z0-9]*[a-z0-9])$`)
	localName  = regexp.MustCompile(`\.(local|internal|localhost)$`)
)

// rules are what a service may connect to besides the default.
type rules struct {
	Repository, Service, Namespace string
	From, To                       []string // namespaces
	Ranges                         []addressRange
	Hosts                          []string // these need Cilium, which learns their addresses from the DNS answers it passes on
	Storage                        *storage
	Databases                      []string
	Private                        []netip.Prefix // stay closed: whoever runs a listed name can point it there
}

type addressRange struct {
	CIDR string
	Port int
}

// storage is where a cluster's buckets are: a name on the internet, or a service in the cluster.
type storage struct {
	Host, Service string
	Port          int
}

// networkRules writes the service's own rules, from its network values. They open only this side: the other tenant has to list this one too
// (docs/platform/network-isolation.md).
func (r *renderer) networkRules(t target, layers []string, claims []claimFile) error {
	values, err := MergeFiles(layers)
	if err != nil {
		return err
	}
	s, net := r.service, child(values, "network")
	to := child(net, "allowTo")
	n := rules{Repository: s.repository, Service: s.name, Namespace: s.namespace, Private: private}
	if n.From, err = peers(net["allowFrom"]); err != nil {
		return err
	}
	if n.To, err = peers(to["tenants"]); err != nil {
		return err
	}
	if n.Ranges, err = ranges(to["ranges"]); err != nil {
		return err
	}
	for _, name := range list(to["hosts"]) {
		name = strings.ToLower(name)
		if !publicName.MatchString(name) || localName.MatchString(name) || len(name) > 253 {
			return fmt.Errorf("network: '%s' must be an exact public name, like api.example.com", name)
		}
		n.Hosts = append(n.Hosts, name)
	}
	n.Databases = claimed(claims, "Postgres")
	if len(claimed(claims, "Bucket")) > 0 {
		n.Storage = r.storage(t)
	}
	if len(n.From)+len(n.To)+len(n.Ranges)+len(n.Hosts)+len(n.Databases) == 0 && n.Storage == nil {
		return nil
	}
	text, err := fill("network.yaml.tmpl", n)
	r.out[path.Join(t.dir(), "_cluster", "tenants", s.namespace, s.name+".yaml")] = text
	return err
}

func peers(listed any) ([]string, error) {
	var namespaces []string
	for _, tenant := range list(listed) {
		name := strings.ToLower(tenant)
		if !repositoryName.MatchString(name) {
			return nil, fmt.Errorf("network: tenant '%s' must be <org>/<repo>", tenant)
		}
		namespaces = append(namespaces, NamespaceOf(name))
	}
	return namespaces, nil
}

func ranges(listed any) ([]addressRange, error) {
	items, _ := listed.([]any)
	var out []addressRange
	for _, i := range items {
		item, _ := i.(object)
		cidr := text(item["cidr"])
		prefix, err := netip.ParsePrefix(cidr)
		if err != nil || !prefix.Addr().Is4() {
			return nil, fmt.Errorf("network: '%s' must be an IPv4 range, like 203.0.113.0/24", cidr)
		}
		for _, p := range private {
			if prefix.Overlaps(p) {
				return nil, fmt.Errorf("network: '%s' includes private or reserved addresses (%s)", cidr, p)
			}
		}
		port, err := strconv.Atoi(text(item["port"]))
		if err != nil || port < 1 || port > 65535 {
			return nil, fmt.Errorf("network: '%s' needs a port from 1 to 65535", cidr)
		}
		out = append(out, addressRange{cidr, port})
	}
	return out, nil
}

// storage returns where the cluster's buckets are. It opens the storage service and not one bucket, as they share addresses. What a service
// may do there is up to its cloud identity.
func (r *renderer) storage(t target) *storage {
	switch region := r.platform.regions[t.Region].Providers[t.Provider]; {
	// On a laptop, the forwarding Services in local/scripts/register-cluster.sh. Only the port, not all that address has.
	case t.Provider == "kind" && t.Storage == "s3":
		return &storage{Service: "aws-emulator", Port: 4566}
	case t.Provider == "kind" && t.Storage == "s3-compatible":
		return &storage{Service: "s3-compatible", Port: 3900}
	case t.Storage == "s3":
		return &storage{Host: "s3." + region + ".amazonaws.com", Port: 443}
	case t.Storage == "gcs":
		return &storage{Host: "storage.googleapis.com", Port: 443}
	}
	// shortcut: add the site's storage address to the inventory before the first real self-hosted site.
	fmt.Fprintf(r.Stderr, "note: %s: %s can't reach its bucket, the inventory has no address for %s storage\n", t.Name, r.service.name, t.Storage)
	return nil
}
