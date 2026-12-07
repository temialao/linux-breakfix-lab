SHELL := /usr/bin/env bash

TF_DIR := terraform

# Lazily resolves your public IPv4 when a Terraform target needs it.
# Override on the command line: make plan MY_IP_CIDR=1.2.3.4/32
MY_IP_CIDR ?= $(or $(patsubst %,%/32,$(strip $(shell curl -4 -fsS --max-time 10 https://checkip.amazonaws.com | tr -d '[:space:]' | grep -Ex '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+'))),$(error Failed to detect public IP from https://checkip.amazonaws.com. Override with MY_IP_CIDR=<ip>/32))

TF_TARGETS := plan
$(TF_TARGETS): export TF_VAR_my_ip_cidr = $(MY_IP_CIDR)

.PHONY: test plan

test:
	@set -euo pipefail; \
	terraform fmt -check -recursive; \
	terraform -chdir=$(TF_DIR) init -backend=false -input=false; \
	terraform -chdir=$(TF_DIR) validate; \
	shopt -s nullglob; \
	scripts=(faults/*/*.sh); \
	if (( $${#scripts[@]} > 0 )); then \
		shellcheck "$${scripts[@]}"; \
	else \
		echo "No scripts in faults/*/*.sh; skipping shellcheck."; \
	fi; \
	if [[ -d triage/tests ]]; then \
		pytest triage/tests; \
	else \
		echo "No triage/tests directory; skipping pytest."; \
	fi

plan:
	@set -euo pipefail; \
	terraform -chdir=$(TF_DIR) init -input=false; \
	terraform -chdir=$(TF_DIR) plan
