SHELL := /usr/bin/env bash

TF_DIR := terraform
SSH_KEY ?= ~/.ssh/breakfix-lab
SSH_KNOWN_HOSTS := ~/.ssh/breakfix-lab_known_hosts
SSH_OPTS = -i "$(patsubst ~%,$(HOME)%,$(SSH_KEY))" -o "UserKnownHostsFile=$(patsubst ~%,$(HOME)%,$(SSH_KNOWN_HOSTS))" -o StrictHostKeyChecking=accept-new

# Lazily resolves your public IPv4 when a Terraform target needs it.
# Override on the command line: make plan MY_IP_CIDR=1.2.3.4/32
MY_IP_CIDR ?= $(or $(patsubst %,%/32,$(strip $(shell curl -4 -fsS --max-time 10 https://checkip.amazonaws.com | tr -d '[:space:]' | grep -Ex '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+'))),$(error Failed to detect public IP from https://checkip.amazonaws.com. Override with MY_IP_CIDR=<ip>/32))

TF_TARGETS := plan up down
$(TF_TARGETS): export TF_VAR_my_ip_cidr = $(MY_IP_CIDR)

CMD ?=
ssh: export LAB_SSH_CMD = $(value CMD)

.PHONY: test plan up down ssh

test:
	@set -euo pipefail; \
	terraform fmt -check -recursive; \
	terraform -chdir=$(TF_DIR) init -backend=false -input=false; \
	terraform -chdir=$(TF_DIR) validate; \
	shopt -s nullglob; \
	scripts=(faults/*/*.sh terraform/cloud-init/*.sh); \
	if (( $${#scripts[@]} > 0 )); then \
		shellcheck "$${scripts[@]}"; \
	else \
		echo "No shell scripts found; skipping shellcheck."; \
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

up:
	@set -euo pipefail; \
	terraform -chdir=$(TF_DIR) init -input=false; \
	terraform -chdir=$(TF_DIR) apply

down:
	@set -euo pipefail; \
	terraform -chdir=$(TF_DIR) destroy; \
	rm -f "$(patsubst ~%,$(HOME)%,$(SSH_KNOWN_HOSTS))"

ssh:
	@set -euo pipefail; \
	host="$(HOST)"; \
	case "$$host" in \
		storage|client-1|client-2) ;; \
		*) echo "Usage: make ssh HOST=storage|client-1|client-2 [CMD='<command>']" >&2; exit 1 ;; \
	esac; \
	ip="$$(terraform -chdir=$(TF_DIR) output -json public_ips | python3 -c 'import json, sys; ip = json.load(sys.stdin).get(sys.argv[1], ""); print(ip) if ip else sys.exit(f"No public IP found for {sys.argv[1]}")' "$$host")"; \
	if [[ -n "$$LAB_SSH_CMD" ]]; then \
		exec ssh $(SSH_OPTS) "ubuntu@$$ip" -- "$$LAB_SSH_CMD"; \
	else \
		exec ssh $(SSH_OPTS) "ubuntu@$$ip"; \
	fi
