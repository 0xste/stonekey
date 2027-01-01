package render

const labelClaim = "stonekey.xyz/logical-name"

// claim is a tenant's claim as it goes on the hub. Only its name and spec are the tenant's: any other metadata, such as annotations,
// finalizers or owners, could steer Argo CD or Crossplane there.
type claim struct {
	APIVersion string        `yaml:"apiVersion"`
	Kind       string        `yaml:"kind"`
	Metadata   claimMetadata `yaml:"metadata"`
	Spec       object        `yaml:"spec"`
}

type claimMetadata struct {
	Name        string            `yaml:"name"`
	Namespace   string            `yaml:"namespace"`
	Labels      map[string]string `yaml:"labels"`
	Annotations map[string]string `yaml:"annotations,omitempty"`
}

type claimFile struct {
	file string
	docs []claim
}
