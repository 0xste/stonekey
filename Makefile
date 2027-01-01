# Stonekey local platform: KIND (Podman) clusters, hub and spoke.
#
#   hub (local-mgmt-1, inventory role: mgmt)   git-server, Argo CD, Crossplane. No tenants.
#   workload clusters (the other local entries) platform node pool (Envoy Gateway, ...) + tenant node pool.
#                                               Nothing is bootstrapped on them: the hub registers
#                                               those it makes, local/scripts/register-cluster.sh the others, and Argo CD there syncs them.
#
# Argo CD reconciles straight from the GitOps repo (build/gitops/, a git repo only scripts commit to), which is
# mounted into the hub node and served there by git-server. `make help` lists the targets.
# Workload targets act on CLUSTER (default local-dev-1). Memory needs: docs/platform/local.md.

SHELL := /usr/bin/env bash
.SHELLFLAGS := -euo pipefail -c

export KIND_EXPERIMENTAL_PROVIDER ?= podman

# --- Site-specific extension points ---------------------------------------------
# Everything environment-specific (proxies, private mirrors, extra trust, ...) lives in an optional,
# gitignored .local/local.mk (machine-only scripts and values go in .local/ too). The repo itself assumes a plain network.
#   LOCAL_HOOK               script called as: <hook> podman-ready
#                                              <hook> cluster-created <cluster>   (after kind create, every node)
#                                              <hook> pre-bootstrap <cluster>     (hub, before the Helm installs)
#   ARGOCD_EXTRA_VALUES      extra values files for the Argo CD chart (space-separated)
#   CROSSPLANE_EXTRA_VALUES  extra values files for the Crossplane chart
#   IMAGE_BUILD_ARGS         extra flags for `<runtime> build` (local/scripts/build-image.sh, emulator-image.sh)
LOCAL_HOOK              ?=
ARGOCD_EXTRA_VALUES     ?=
CROSSPLANE_EXTRA_VALUES ?=
IMAGE_BUILD_ARGS        ?=
-include .local/local.mk
-include .local/github.mk
export IMAGE_BUILD_ARGS ARGOCD_EXTRA_VALUES CROSSPLANE_EXTRA_VALUES
# Services this laptop doesn't run (make service-off).
export SERVICES_OFF := $(shell cat .local/services-off 2>/dev/null)
hook = $(if $(LOCAL_HOOK),$(LOCAL_HOOK) $(1),true)
CLUSTER        ?= local-dev-1
PODMAN_MACHINE ?= podman-machine-default
# Where the container runtime listens, on the machine the containers run in.
CONTAINER_SOCKET ?= $(if $(filter podman,$(KIND_EXPERIMENTAL_PROVIDER)),/run/podman/podman.sock,/var/run/docker.sock)
PODMAN_CPUS    ?= 8
PODMAN_MEMORY  ?= 14336
REG_PORT       ?= 5050
export REGISTRY := localhost:$(REG_PORT)
GITOPS_DIR     := $(CURDIR)/build/gitops

INVENTORY := platform/inventory/clusters.yaml
HUB               := $(shell yq '.clusters[] | select(.provider == "kind" and .role == "mgmt") | .cluster' $(INVENTORY))
WORKLOAD_CLUSTERS := $(shell yq '.clusters[] | select(.provider == "kind" and (.role // "workload") == "workload") | .cluster' $(INVENTORY))
LOCAL_CLUSTERS    := $(HUB) $(WORKLOAD_CLUSTERS)
# Run one group at a time next to the hub: prod (the active/active pair, for geo tests) or preprod.
PROD_CLUSTERS    := $(shell yq '.clusters[] | select(.provider == "kind" and (.role // "workload") == "workload" and .env == "production") | .cluster' $(INVENTORY))
PREPROD_CLUSTERS := $(filter-out $(PROD_CLUSTERS),$(WORKLOAD_CLUSTERS))
inv = $(shell C=$(CLUSTER) yq '.clusters[] | select(.provider == "kind" and (.role // "workload") == "workload" and .cluster == strenv(C)) | .$(1)' $(INVENTORY))
ENV            := $(call inv,env)
REGION         := $(call inv,region)

# Every kubectl/helm call names its context. The kubeconfig also holds production clusters.
KUBECTX  := kind-$(CLUSTER)
KUBECTL  := kubectl --context $(KUBECTX)
HUBCTX   := kind-$(HUB)
HKUBECTL := kubectl --context $(HUBCTX)
HHELM    := helm --kube-context $(HUBCTX)
UI_PORT ?= 8080
# Tools are pinned in .mise.toml. Run them through mise when they aren't on PATH.
MISE := $(if $(shell command -v bats),,mise exec --)
running = grep -qx $(1) <<<"$$(kind get clusters 2>/dev/null)"
# Made by the hub, from its row (docs/platform/clusters.md), and not by KIND.
FROM_ROW := $(filter-out null,$(call inv,kubernetes))

.PHONY: help traffic-map check-cluster up up-hub ensure-hub up-all up-prod up-preprod down down-hub down-all down-prod down-preprod \
        reset podman-up podman-resize gitops limits hub-cluster cluster register registry images emulator-image \
        publish-platform service-off service-on bootstrap-hub hub-sign-in sync wait wait-hub status deploy-repo github-app github-sign-in ui telemetry-ui check-dashboards secrets-ui secrets-restore drill-hub kubeconfig \
        edge-up edge-down test test-render test-cli test-crossplane test-chart test-manifests test-policies test-edge test-openbao test-geo test-all clean review-change test-claims claim check-claim open-network telemetry-agents

help: ## Show targets
	@grep -E '^[a-zA-Z_-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  \033[36m%-16s\033[0m %s\n", $$1, $$2}'
	@echo; echo "  hub: $(HUB)   workload clusters: $(WORKLOAD_CLUSTERS)   (CLUSTER=$(CLUSTER))"

check-cluster:
	@[ -n "$(ENV)" ] || { echo "error: CLUSTER=$(CLUSTER) is not a local workload cluster in $(INVENTORY) ($(WORKLOAD_CLUSTERS))"; exit 1; }

# --- Lifecycle --------------------------------------------------------------

up-hub: podman-up gitops images publish-platform hub-cluster bootstrap-hub hub-sign-in wait-hub ## Create the hub (Argo CD, Crossplane, AWS Emulator) and wait until it's Healthy
	@echo; echo "hub $(HUB) is up.  make up CLUSTER=<workload cluster> | make ui"

ensure-hub: ## Bring the hub up unless it's already running
	@if $(call running,$(HUB)); then echo "hub $(HUB) is running"; else $(MAKE) --no-print-directory up-hub; fi

up: check-cluster podman-up gitops images publish-platform ensure-hub cluster register wait ## Create workload CLUSTER, register it with the hub, wait until its apps are Healthy
	@echo; echo "$(CLUSTER) ($(ENV)/$(REGION)) is up.  make test CLUSTER=$(CLUSTER) | make status CLUSTER=$(CLUSTER)"

up-all: ## Hub + every workload cluster (untested; see up-prod / up-preprod)
	@for c in $(WORKLOAD_CLUSTERS); do $(MAKE) --no-print-directory up CLUSTER=$$c || exit 1; done

up-prod: down-preprod ## Delete the preprod clusters, then hub + the prod pair (local-prod-us1 + local-prod-eu1)
	@for c in $(PROD_CLUSTERS); do $(MAKE) --no-print-directory up CLUSTER=$$c || exit 1; done

up-preprod: down-prod ## Delete the prod pair, then hub + the preprod clusters (dev + acceptance)
	@for c in $(PREPROD_CLUSTERS); do $(MAKE) --no-print-directory up CLUSTER=$$c || exit 1; done

down-prod: ## Deregister and delete the prod pair (the hub stays)
	@for c in $(PROD_CLUSTERS); do $(MAKE) --no-print-directory down CLUSTER=$$c || exit 1; done

down-preprod: ## Deregister and delete the preprod clusters (the hub stays)
	@for c in $(PREPROD_CLUSTERS); do $(MAKE) --no-print-directory down CLUSTER=$$c || exit 1; done

down: check-cluster ## Deregister CLUSTER from the hub and delete it (hub, registry, images and the GitOps repo stay)
ifneq ($(FROM_ROW),)
	@STOP=$(CLUSTER) $(MAKE) --no-print-directory publish-platform
	@! $(call running,$(HUB)) || $(HKUBECTL) -n clusters wait cluster.cluster.x-k8s.io/$(CLUSTER) --for=delete --timeout=5m
	@# So that Argo CD forgets what ran there (register-cluster.sh).
	@! $(call running,$(HUB)) || $(HKUBECTL) -n argocd delete pod -l app.kubernetes.io/name=argocd-application-controller --ignore-not-found >/dev/null
else
	@if $(call running,$(HUB)); then local/scripts/register-cluster.sh --remove $(CLUSTER); fi
	kind delete cluster --name $(CLUSTER) || true
endif
	rm -rf build/$(CLUSTER)

down-hub: ## Delete the hub. Workload clusters keep running their workloads, unmanaged, until it's back. Buckets stay
	@local/scripts/hub-made-clusters.sh
	kind delete cluster --name $(HUB) || true
	rm -rf build/$(HUB)

down-all: ## Delete every local cluster (hub included), the storage with its buckets, and the registry container (PURGE=1 also drops stored images)
	@for c in $(LOCAL_CLUSTERS); do kind delete cluster --name $$c || true; done
	local/scripts/registry.sh down
	local/scripts/storage.sh down
	rm -rf build

reset: down up ## Rebuild workload CLUSTER from scratch (the hub keeps its state)

# --- Podman -----------------------------------------------------------------

podman-up: ## Start the Podman machine (skipped on Docker; refuses if it has less than PODMAN_MEMORY)
ifeq ($(KIND_EXPERIMENTAL_PROVIDER),podman)
	@podman machine inspect $(PODMAN_MACHINE) >/dev/null 2>&1 \
	  || podman machine init --rootful --cpus $(PODMAN_CPUS) --memory $(PODMAN_MEMORY) --disk-size 80 $(PODMAN_MACHINE)
	@mem=$$(podman machine inspect $(PODMAN_MACHINE) --format '{{.Resources.Memory}}'); \
	 if [ "$$mem" -lt "$(PODMAN_MEMORY)" ]; then \
	   echo "Podman machine has $${mem}MiB, which is less than the $(PODMAN_MEMORY)MiB needed. Run 'make podman-resize' (it stops the machine)."; exit 1; \
	 fi
	@[ "$$(podman machine inspect $(PODMAN_MACHINE) --format '{{.State}}')" = running ] || podman machine start $(PODMAN_MACHINE)
endif
	@$(call hook,podman-ready)

podman-resize: ## Stop the Podman machine and set CPUs/memory (affects everything else using this Podman machine)
	podman machine stop $(PODMAN_MACHINE) || true
	podman machine set --cpus $(PODMAN_CPUS) --memory $(PODMAN_MEMORY) $(PODMAN_MACHINE)
	podman machine start $(PODMAN_MACHINE)

# --- GitOps repo + clusters ---------------------------------------------------

gitops: ## Create the local GitOps repo (bot-only commits, post-commit hook refreshes Argo CD on the hub)
	@GITOPS_DIR=$(GITOPS_DIR) local/scripts/gitops-init.sh

limits: ## Raise the file-watch limits of the machine the containers run in. A restart of that machine resets them
	@# Several kind clusters run out of them, and kube-proxy crashes: https://kind.sigs.k8s.io/docs/user/known-issues/#pod-errors-due-to-too-many-open-files
	@$(KIND_EXPERIMENTAL_PROVIDER) run --rm --privileged --entrypoint sh "$$(yq '.nodes[0].image' local/kind/mgmt.yaml)" -ec ' \
	   for limit in max_user_instances=1280 max_user_watches=524288; do \
	     f=/proc/sys/fs/inotify/$${limit%=*}; [ "$$(cat $$f)" -ge "$${limit#*=}" ] || echo "$${limit#*=}" >$$f; \
	   done'

hub-cluster: limits ## Create the hub KIND cluster (GitOps repo mounted) and wire the registry
	@if ! $(call running,$(HUB)); then \
	   mkdir -p build/$(HUB); \
	   sed 's#$${GITOPS_DIR}#$(GITOPS_DIR)#; s#$${CONTAINER_SOCKET}#$(CONTAINER_SOCKET)#' local/kind/mgmt.yaml >build/$(HUB)/kind.yaml; \
	   kind create cluster --name $(HUB) --config build/$(HUB)/kind.yaml --wait 120s; \
	 fi
	@local/scripts/api-server.sh $(HUB)
	@$(call hook,cluster-created $(HUB))
	@local/scripts/registry.sh up
	@CLUSTER_NAME=$(HUB) KUBECTX=$(HUBCTX) local/scripts/registry.sh wire >/dev/null
	@local/scripts/storage.sh up && local/scripts/storage.sh wire $(HUB) >/dev/null

cluster: check-cluster limits ## Create workload CLUSTER (control plane + platform node + tenant node) and wire the registry
ifneq ($(FROM_ROW),)
	@START=$(CLUSTER) $(MAKE) --no-print-directory publish-platform
	@# Its nodes are ready only once it is registered, as Argo CD then installs its network.
	@for _ in $$(seq 100); do $(HKUBECTL) -n clusters get cluster.cluster.x-k8s.io/$(CLUSTER) >/dev/null 2>&1 && break; sleep 3; done
	@$(HKUBECTL) -n clusters wait cluster.cluster.x-k8s.io/$(CLUSTER) --for=condition=ControlPlaneInitialized --timeout=10m
	@local/scripts/kubeconfig.sh $(CLUSTER)
else
	@if ! $(call running,$(CLUSTER)); then \
	   mkdir -p build/$(CLUSTER); cp local/kind/workload.yaml build/$(CLUSTER)/kind.yaml; \
	   kind create cluster --name $(CLUSTER) --config build/$(CLUSTER)/kind.yaml; \
	 fi
	@local/scripts/api-server.sh $(CLUSTER)
endif
	@$(call hook,cluster-created $(CLUSTER))
	@$(MAKE) --no-print-directory registry CLUSTER=$(CLUSTER)

register: check-cluster ## Register workload CLUSTER with the hub, or wait until the hub did, if it made it
ifneq ($(FROM_ROW),)
	@for _ in $$(seq 100); do $(HKUBECTL) get registeredcluster/$(CLUSTER) >/dev/null 2>&1 && break; sleep 3; done
	@$(HKUBECTL) wait registeredcluster/$(CLUSTER) --for=condition=Ready --timeout=10m
else
	@local/scripts/register-cluster.sh $(CLUSTER)
endif

registry: check-cluster ## Start the shared registry and wire it into every node of CLUSTER
	@local/scripts/registry.sh up
	@CLUSTER_NAME=$(CLUSTER) KUBECTX=$(KUBECTX) local/scripts/registry.sh wire >/dev/null

images: emulator-image ## Build/push the platform images (content-addressed tags)
	@local/scripts/build-image.sh git-server >build/git-server.image && cat build/git-server.image
	@GITOPS_DIR=$(GITOPS_DIR) $(MISE) local/scripts/sign-images.sh

emulator-image: ## Build/push the AWS Emulator image pinned in local/images/aws-emulator/VERSION.lock (REFRESH=1 to update)
	@local/scripts/registry.sh up >/dev/null
	@local/scripts/emulator-image.sh

publish-platform: gitops ## Assemble the hub tree (platform/hub + claims + local/emulators + EnvironmentConfigs) and platform/workload into the GitOps repo
	@GITOPS_DIR=$(GITOPS_DIR) platform/render/publish-platform.sh

service-off: ## Stop a service on this laptop, until service-on: SERVICE=<org>/<repo>/<service>. Its claims and data stay
	@local/scripts/service.sh off "$(SERVICE)"

service-on: ## Run it again: SERVICE=<org>/<repo>/<service>
	@local/scripts/service.sh on "$(SERVICE)"

# --- Bootstrap (the only imperative step, hub only) ----------------------------

bootstrap-hub: ## git-server, Argo CD and the root Applications, on the hub. Argo CD installs the rest
	@$(call hook,pre-bootstrap $(HUB))
	@[ -s build/git-server.image ] || $(MAKE) --no-print-directory images
	@local/scripts/openbao-key.sh
	@local/scripts/github-sign-in.sh --apply
	@sed "s#\$${GIT_SERVER_IMAGE}#$$(cat build/git-server.image)#" local/manifests/git-server.yaml | $(HKUBECTL) apply -f - >/dev/null
	@# Once, at the version and with the values Argo CD then manages itself with.
	@$(HHELM) upgrade --install argocd argo-cd --repo https://argoproj.github.io/argo-helm \
	   --version "$$(yq '.spec.sources[0].targetRevision' platform/hub/addons/argocd.yaml)" \
	   -n argocd --create-namespace -f local/values/argocd-values.yaml $(addprefix -f ,$(ARGOCD_EXTRA_VALUES)) --wait --timeout 10m >/dev/null
	@$(HKUBECTL) -n stonekey-system rollout status deploy/git-server --timeout=2m >/dev/null
	@$(HKUBECTL) apply -f $(GITOPS_DIR)/platform/hub/root-apps.yaml

# --- Operate (Argo CD lives on the hub) -------------------------------------------

sync: ## Hard-refresh every Argo Application on the hub (commits already trigger a refresh)
	@for app in $$($(HKUBECTL) -n argocd get applications -o name); do \
	  $(HKUBECTL) -n argocd annotate $$app argocd.argoproj.io/refresh=hard --overwrite >/dev/null; done
	@echo "$(HUB): refresh requested"

# wait_apps <label selector>,<min count>,<what>: block until those hub Applications are Synced + Healthy.
define wait_apps
	@deadline=$$(( $$(date +%s) + $${WAIT_TIMEOUT:-900} )); start=$$(date +%s); \
	 while :; do \
	   bad=$$($(HKUBECTL) -n argocd get applications -l '$(1)' -o jsonpath='{range .items[*]}{.metadata.name}={.status.sync.status}/{.status.health.status}{"\n"}{end}' | grep -v '=Synced/Healthy$$' || true); \
	   n=$$($(HKUBECTL) -n argocd get applications -l '$(1)' --no-headers 2>/dev/null | wc -l | tr -d ' '); \
	   if [ -z "$$bad" ] && [ "$$n" -ge $(2) ]; then echo "$(3): $$n applications Synced/Healthy after $$(( $$(date +%s) - start ))s"; break; fi; \
	   if [ $$(date +%s) -gt $$deadline ]; then echo "timed out waiting for $(3) ($$n applications):"; echo "$$bad"; exit 1; fi; \
	   echo "waiting: $$(echo $$bad | tr '\n' ' ')"; sleep 15; \
	 done
endef

hub-sign-in: ## Let people sign in to the hub's OpenBao, which tenants' setup needs
	@local/scripts/openbao-sign-in.sh

wait-hub: ## Block until the hub's own Applications (platform-mgmt, argocd, crossplane) and tenants are Synced + Healthy
	$(call wait_apps,stonekey.xyz/cluster=$(HUB),3,$(HUB))

wait: check-cluster ## Block until CLUSTER's Applications on the hub are Synced + Healthy (WAIT_TIMEOUT seconds, default 900)
	$(call wait_apps,stonekey.xyz/cluster=$(CLUSTER),5,$(CLUSTER))

status: check-cluster ## CLUSTER's Argo apps and Crossplane objects (hub), nodes and tenant pods (CLUSTER)
	@$(HKUBECTL) -n argocd get applications -l stonekey.xyz/cluster=$(CLUSTER)
	@echo; $(HKUBECTL) get providers.pkg.crossplane.io,functions.pkg.crossplane.io
	@echo; $(HKUBECTL) get buckets.platform.stonekey.xyz -A 2>/dev/null || true
	@echo; $(HKUBECTL) get managed -A 2>/dev/null || true
	@echo; $(KUBECTL) get nodes -L stonekey.xyz/node-pool
	@echo; $(KUBECTL) get pods -A -o wide --field-selector=metadata.namespace!=kube-system

deploy-repo: ## Make the repository that says what runs on the clusters, and give the bot a new key for it
	@local/scripts/deploy-repo.sh

github-app: ## Make this repository's own GitHub App, which checks services in other repositories, and keep its key in the Actions secrets
	@local/scripts/github-app.py

github-sign-in: ## Sign in with the real GitHub: asks for an OAuth app's ID and secret, keeps them in .local/, and publishes
	@local/scripts/github-sign-in.sh
	@$(MAKE) --no-print-directory publish-platform

ui: ## Port-forward Argo CD on the hub to http://localhost:UI_PORT, with its sign-in, and print the admin password
	@echo "sign in as admin@example.com (everything) or owner@example.com (their tenant)  password: local-only"
	@echo "user: admin  password: $$($(HKUBECTL) -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d)"
	@$(HKUBECTL) -n dex port-forward svc/dex 5556:5556 >/dev/null & trap "kill $$!" EXIT; \
	  $(HKUBECTL) -n argocd port-forward svc/argocd-server $(UI_PORT):80

telemetry-ui: ## Port-forward Grafana on the hub to http://localhost:3000, with its sign-in
	@echo "http://localhost:3000  sign in as admin@example.com (every tenant) or owner@example.com (their own)  password: local-only"
	@$(HKUBECTL) -n dex port-forward svc/dex 5556:5556 >/dev/null & trap "kill $$!" EXIT; \
	  $(HKUBECTL) -n telemetry port-forward svc/grafana 3000:3000

telemetry-agents: ## Open the way in for your AI agent on http://localhost:8000, with its sign-in (publish with TELEMETRY_AGENTS=on first)
	@echo "http://localhost:8000/<org>--<repo>/mcp, or /platform-agents/mcp for platform admins. Leave this open. Setup: docs/platform/telemetry-agents-setup.md"
	@$(HKUBECTL) -n dex port-forward svc/dex 5556:5556 >/dev/null & trap "kill $$!" EXIT; \
	  $(HKUBECTL) -n telemetry port-forward svc/agents 8000:8000

traffic-map: ## Port-forward the traffic map of CLUSTER to http://localhost:12000, with its sign-in, for platform admins
	@echo "http://localhost:12000  sign in as admin@example.com  password: local-only, or with GitHub"
	@$(HKUBECTL) -n dex port-forward svc/dex 5556:5556 >/dev/null & trap "kill $$!" EXIT; \
	  kubectl --context $(KUBECTX) -n traffic-map port-forward svc/traffic-map 12000:80

check-dashboards: ## Ask the hub every question in Grafana's dashboards, and fail for a panel without data (TENANT=<org>--<repo>)
	@local/scripts/check-dashboards.sh $(TENANT)

secrets-ui: ## Port-forward OpenBao's page and its sign-in, to enter a tenant's secrets
	@echo "http://localhost:8200/ui/  method: OIDC, role: <org>--<repo> or <org>--<repo>--<service>, and .team after it for a team"
	@echo "people: {owner,member,stranger}@example.com  password: local-only"
	@$(HKUBECTL) -n dex port-forward svc/dex 5556:5556 >/dev/null & trap "kill $$!" EXIT; \
	  $(HKUBECTL) -n openbao port-forward svc/openbao 8200:8200

drill-hub: ## Recovery drill: lose the hub, bring it back, and say how long it took and what was lost. CONFIRM=yes does it
	@CLUSTER=$(CLUSTER) CONFIRM=$(CONFIRM) local/scripts/drill-hub.sh

secrets-restore: ## List the hub's OpenBao backups, or put one back: FROM=<backup>. Backs up what is there first
	@local/scripts/openbao-restore.sh $(FROM)

# HUB has a default, but not for this.
open-network: ## Remove every network rule on a hub, when one cuts something off: HUB=<hub>. Stops deploys. CONFIRM=yes does it
	@CONFIRM=$(CONFIRM) local/scripts/open-network.sh $(if $(filter command line,$(origin HUB)),$(HUB))

LOCAL_KUBECONFIG := $(CURDIR)/build/kubeconfig

kubeconfig: ## Write a kubeconfig with only the running local clusters, hub included (no prod contexts), to build/kubeconfig
	@mkdir -p build && rm -f $(LOCAL_KUBECONFIG)
	@running="$$(kind get clusters 2>/dev/null)"; n=0; \
	for c in $(LOCAL_CLUSTERS); do \
	  grep -qx "$$c" <<<"$$running" || { echo "  skip $$c (not running)"; continue; }; \
	  local/scripts/kubeconfig.sh $$c $(LOCAL_KUBECONFIG) >/dev/null 2>&1 && echo "  + kind-$$c" && n=$$((n+1)); \
	done; \
	[ $$n -gt 0 ] || { echo "error: no local clusters running"; exit 1; }; \
	chmod 600 $(LOCAL_KUBECONFIG); \
	echo; echo "  KUBECONFIG=$(LOCAL_KUBECONFIG) k9s      (:ctx switches between local clusters only)"

# --- Global edge (geo routing) ---------------------------------------------------

edge-up: ## Run the global edge on http://localhost:8088 (regional + global hostnames, geo failover)
	@local/edge/edge.sh up

edge-down: ## Remove the global edge
	@local/edge/edge.sh down

# --- Tests (fast to slow) ------------------------------------------------------

SERVICE ?= tenant/example-service/.stonekey/example-api
BASE    ?= origin/main
review-change: ## What your change does to a service on every cluster, and its risk (SERVICE=, BASE=<git ref>). Deploys nothing
	@$(MISE) platform/render/stonekey.sh review $(SERVICE) $(BASE)

RENDER_TESTS ?= platform/render/tests
test-render: ## Renderer contract: placement, overlays, claims, tenancy, bot-only repo (no cluster)
	@# Four at a time where GNU parallel is installed, as on GitHub.
	@$(MISE) bats $(if $(shell command -v parallel),--jobs 4) $(RENDER_TESTS)

test-cli: ## The CLI: gofmt, vet and unit tests (no cluster)
	@# Go fetches the version in go.mod by itself, and its gofmt comes with it.
	@cd cli && out="$$("$$(go env GOROOT)/bin/gofmt" -l .)" && { [ -z "$$out" ] || { echo "run gofmt on: $$out"; exit 1; }; } \
	  && go mod tidy -diff && go vet ./... && go test -race ./...

test-crossplane: ## crossplane render + validate for every XRD/composition and real claim (no cluster)
	@DOCKER_HOST=$${DOCKER_HOST:-unix:///var/run/docker.sock} $(MISE) platform/hub/crossplane/tests/crossplane-check.sh

claim: ## Start a new kind of claim, with every answer still open: NAME=<name>
	@platform/claims/new.sh $(NAME)

check-claim: ## Everything about one kind of claim that needs no cluster: NAME=bucket (docs/platform/claims.md)
	@$(MISE) platform/claims/check.sh $(NAME)

test-claims: ## Every kind of claim, and broken ones that check-claim has to refuse (no cluster)
	@$(MISE) bats platform/claims/tests

test-chart: ## Workload chart: helm-unittest (chart + target suites) + lint every target (no cluster)
	@# -f globs resolve relative to the chart dir, so the target suites are reached via ../../platform.
	@helm unittest -f 'tests/**/*_test.yaml' -f '../../platform/targets/tests/*_test.yaml' charts/workload \
	  && for t in platform/targets/*.yaml; do helm lint charts/workload -f $$t --set image.name=x --set image.tag=y >/dev/null || exit 1; done \
	  && echo "chart lint OK (all targets)"

test: check-cluster ## End to end on CLUSTER via the hub: the example service, then a throwaway tenant (isolation, removal)
	@[ "$(EXAMPLE)" = off ] || local/scripts/e2e.sh $(KUBECTX) $(HUBCTX)
	@[ "$(TENANTS)" = off ] || local/scripts/tenant-e2e.sh $(KUBECTX) $(HUBCTX)

test-manifests: ## Schema-check every target's rendered manifests and the platform's own, for this and the next Kubernetes version
	@mkdir -p build/manifests; for t in platform/targets/*.yaml; do \
	  helm template example charts/workload -f $$t --set image.name=x --set image.tag=y >build/manifests/$$(basename $$t) || exit 1; done
	@$(MISE) platform/render/check-schemas.sh build/manifests
	@$(MISE) platform/render/check-schemas.sh platform/workload claims platform/telemetry/*.yaml
	@# One file here that Argo CD can't read stops the whole platform from syncing. Its reader is stricter than yq.
	@$(MISE) platform/render/check-schemas.sh platform/cluster-api/*.yaml platform/clusters/*.yaml local/machines/docker.yaml $$(find platform/hub platform/bootstrap platform/tetragon local/emulators -name '*.yaml' ! -path '*/tests/*')

# The CLI also passes an object that no policy looked at, so count the results a policy did give ("Ok").
POLICY_RESULTS := 28
test-policies: ## Check every Kyverno policy against good and bad objects (no cluster)
	@out="$$($(MISE) kyverno test platform/policy-tests --detailed-results --remove-color)" || { echo "$$out"; exit 1; }; \
	 n="$$(grep -c '│ Ok ' <<<"$$out" || true)"; \
	 [ "$$n" = $(POLICY_RESULTS) ] || { echo "$$out"; echo "error: policies gave $$n results, want $(POLICY_RESULTS)"; exit 1; }; \
	 echo "policies OK ($$n results)"

test-edge: ## Validate the generated edge config with envoy (no cluster)
	@local/edge/edge.sh check

CONTAINER_TESTS ?= local/tests
test-openbao: ## OpenBao, the storage and the pages with their local settings, in containers (no cluster)
	@$(MISE) bats $(CONTAINER_TESTS)

test-geo: ## Geo e2e through the edge: regional, global by geography, failover + recovery (prod pair up)
	@local/scripts/geo-e2e.sh

test-all: test-render test-cli test-claims test-crossplane test-chart test-manifests test-policies test-edge test-openbao ## Every offline test
	@echo "all offline tests passed"

clean: ## Remove build output
	rm -rf build
