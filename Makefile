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

.PHONY: test plan up down ssh wait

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
	terraform -chdir=$(TF_DIR) apply; \
	$(MAKE) wait

wait:
	@set -euo pipefail; \
	ips_json="$$(terraform -chdir=$(TF_DIR) output -json public_ips)"; \
	failed=0; \
	for host in storage client-1 client-2; do \
		ip="$$(python3 -c 'import json, sys; ip = json.loads(sys.argv[1]).get(sys.argv[2], ""); print(ip) if ip else sys.exit(f"No public IP found for {sys.argv[2]}")' "$$ips_json" "$$host")"; \
		echo "Waiting for SSH on $$host ($$ip)..."; \
		deadline=$$(( $$(date +%s) + 300 )); \
		ready=0; \
		while true; do \
			if ssh $(SSH_OPTS) -o BatchMode=yes -o ConnectTimeout=5 "ubuntu@$$ip" true 2>/dev/null; then \
				ready=1; \
				break; \
			fi; \
			if (( $$(date +%s) >= deadline )); then \
				break; \
			fi; \
			sleep 5; \
		done; \
		if (( ready == 0 )); then \
			echo "ERROR: $$host ($$ip) did not answer SSH within 300s" >&2; \
			failed=1; \
			continue; \
		fi; \
		echo "SSH ready on $$host; waiting for cloud-init..."; \
		set +e; \
		ci_out="$$(ssh $(SSH_OPTS) -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4 "ubuntu@$$ip" "cloud-init status --wait" 2>&1)"; \
		ci_rc=$$?; \
		set -e; \
		if (( ci_rc == 0 )); then \
			echo "[$$host] $$ci_out"; \
		elif (( ci_rc == 2 )); then \
			echo "[$$host] WARNING: cloud-init finished with recoverable errors (exit 2): $$ci_out"; \
			ssh $(SSH_OPTS) -o BatchMode=yes -o ConnectTimeout=10 "ubuntu@$$ip" "cloud-init status --long" || true; \
		else \
			echo "[$$host] ERROR: cloud-init failed (exit $$ci_rc): $$ci_out" >&2; \
			ssh $(SSH_OPTS) -o BatchMode=yes -o ConnectTimeout=10 "ubuntu@$$ip" "cloud-init status --long" >&2 || true; \
			failed=1; \
		fi; \
	done; \
	exit "$$failed"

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
