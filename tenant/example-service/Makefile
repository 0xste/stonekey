# Tenant workflow for example-api.
SHELL := /usr/bin/env bash
.SHELLFLAGS := -euo pipefail -c

STONEKEY_ROOT ?= $(abspath ../..)
export STONEKEY_ROOT
# Same default as the renderer; GITOPS_DIR overrides both.
GITOPS := $(or $(GITOPS_DIR),$(STONEKEY_ROOT)/build/gitops)
# A repository of its own doesn't need this: its origin says it.
export REPOSITORY := example-org/example-service
NAME := example-api

.PHONY: help validate render deploy diff log

help: ## Show targets
	@grep -E '^[a-zA-Z_-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-8s %s\n", $$1, $$2}'

validate: ## Check values, claims and rendered manifests without deploying anything
	@$(STONEKEY_ROOT)/platform/render/validate.sh .stonekey/$(NAME)

render: ## Render every env/region/cluster and commit to the GitOps repo (running clusters reconcile it)
	scripts/render.sh

deploy: render ## Alias for render: a commit to the GitOps repo is the deploy

diff: ## What the last render changed for this service
	@git -C $(GITOPS) show --stat --format='%h %an %s' HEAD -- 'clusters/*/$(REPOSITORY)/$(NAME)/*'

log: ## Render history for this service
	@git -C $(GITOPS) log --format='%h %ad %s' --date=short -- 'clusters/*/*/*/*/$(REPOSITORY)/$(NAME)/*'
