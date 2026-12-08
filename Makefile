SHELL := /usr/bin/env bash

TF_DIR := terraform
AWS_REGION ?= eu-west-2
SSH_KEY ?= ~/.ssh/breakfix-lab
SSH_KNOWN_HOSTS := ~/.ssh/breakfix-lab_known_hosts
SSH_OPTS = -i "$(patsubst ~%,$(HOME)%,$(SSH_KEY))" -o "UserKnownHostsFile=$(patsubst ~%,$(HOME)%,$(SSH_KNOWN_HOSTS))" -o StrictHostKeyChecking=accept-new

# Lazily resolves your public IPv4 when a Terraform target needs it.
# Override on the command line: make plan MY_IP_CIDR=1.2.3.4/32
MY_IP_CIDR ?= $(or $(patsubst %,%/32,$(strip $(shell curl -4 -fsS --max-time 10 https://checkip.amazonaws.com | tr -d '[:space:]' | grep -Ex '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+'))),$(error Failed to detect public IP from https://checkip.amazonaws.com. Override with MY_IP_CIDR=<ip>/32))

TF_TARGETS := plan up down
$(TF_TARGETS): export TF_VAR_my_ip_cidr = $(MY_IP_CIDR)

NFS_INGRESS ?= true
NFS_INGRESS_VALIDATED = $(if $(filter true false,$(strip $(NFS_INGRESS))),$(if $(filter 1,$(words $(NFS_INGRESS))),$(strip $(NFS_INGRESS)),$(error NFS_INGRESS must be true or false (got "$(NFS_INGRESS)"))),$(error NFS_INGRESS must be true or false (got "$(NFS_INGRESS)")))
plan up: export TF_VAR_nfs_ingress_enabled = $(NFS_INGRESS_VALIDATED)

CMD ?=
ssh: export LAB_SSH_CMD = $(value CMD)

.PHONY: test plan up down ssh wait health leftovers inject revert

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
	py_files=(app/*.py); \
	if (( $${#py_files[@]} > 0 )); then \
		python3 -m py_compile "$${py_files[@]}"; \
	else \
		echo "No Python files in app/*.py; skipping py_compile."; \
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
		last_ssh_err=""; \
		while true; do \
			if ssh_err="$$(ssh $(SSH_OPTS) -o BatchMode=yes -o ConnectTimeout=5 "ubuntu@$$ip" true 2>&1)"; then \
				ready=1; \
				break; \
			fi; \
			last_ssh_err="$$ssh_err"; \
			if (( $$(date +%s) >= deadline )); then \
				break; \
			fi; \
			sleep 5; \
		done; \
		if (( ready == 0 )); then \
			echo "ERROR: $$host ($$ip) did not answer SSH within 300s (last ssh error: $${last_ssh_err:-none})" >&2; \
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

health:
	@set -euo pipefail; \
	ips_json="$$(terraform -chdir=$(TF_DIR) output -json public_ips)"; \
	failed=0; \
	for host in client-1 client-2; do \
		ip="$$(python3 -c 'import json, sys; ip = json.loads(sys.argv[1]).get(sys.argv[2], ""); print(ip) if ip else sys.exit(f"No public IP found for {sys.argv[2]}")' "$$ips_json" "$$host")"; \
		set +e; \
		resp="$$(curl -sS --max-time 5 -w '\n%{http_code}' "http://$$ip:8080/health" 2>&1)"; \
		rc=$$?; \
		set -e; \
		if (( rc != 0 )); then \
			echo "$$host (http://$$ip:8080/health): ERROR (curl exit $$rc): $$resp"; \
			failed=1; \
			continue; \
		fi; \
		code="$${resp##*$$'\n'}"; \
		body="$${resp%$$'\n'*}"; \
		echo "$$host (http://$$ip:8080/health): HTTP $$code $$body"; \
		if [[ "$$code" != "200" ]]; then \
			failed=1; \
		fi; \
	done; \
	exit "$$failed"

leftovers:
	@set -euo pipefail; \
	region="$(AWS_REGION)"; \
	instances="$$(aws ec2 describe-instances --region "$$region" --filters Name=tag:Project,Values=linux-breakfix-lab Name=instance-state-name,Values=pending,running,shutting-down,stopping,stopped --output json)"; \
	volumes="$$(aws ec2 describe-volumes --region "$$region" --filters Name=tag:Project,Values=linux-breakfix-lab --output json)"; \
	sgs="$$(aws ec2 describe-security-groups --region "$$region" --filters Name=tag:Project,Values=linux-breakfix-lab --output json)"; \
	vpcs="$$(aws ec2 describe-vpcs --region "$$region" --filters Name=tag:Project,Values=linux-breakfix-lab --output json)"; \
	keys="$$(aws ec2 describe-key-pairs --region "$$region" --filters Name=key-name,Values=linux-breakfix-lab --output json)"; \
	python3 -c 'import json, sys; region = sys.argv[1]; reservations = json.loads(sys.argv[2]).get("Reservations", []); volumes = json.loads(sys.argv[3]).get("Volumes", []); sgs = json.loads(sys.argv[4]).get("SecurityGroups", []); vpcs = json.loads(sys.argv[5]).get("Vpcs", []); keys = json.loads(sys.argv[6]).get("KeyPairs", []); items = ["instance: %s (%s, %s)" % (i["InstanceId"], i["State"]["Name"], next((t["Value"] for t in i.get("Tags", []) if t.get("Key") == "Name"), "unnamed")) for r in reservations for i in r.get("Instances", [])] + ["volume: %s (%s, %s GiB)" % (v["VolumeId"], v["State"], v["Size"]) for v in volumes] + ["security-group: %s (%s)" % (s["GroupId"], s.get("GroupName", "")) for s in sgs] + ["vpc: %s (%s)" % (v["VpcId"], v.get("CidrBlock", "")) for v in vpcs] + ["key-pair: %s (%s)" % (k["KeyName"], k.get("KeyPairId", "")) for k in keys]; print("No lab resources left") if not items else print("Leftover lab resources in %s:\n%s" % (region, "\n".join("  - " + x for x in items))); sys.exit(0 if not items else 1)' "$$region" "$$instances" "$$volumes" "$$sgs" "$$vpcs" "$$keys"

inject revert:
	@set -euo pipefail; \
	action="$@"; \
	fault="$(FAULT)"; \
	host="$(HOST)"; \
	case "$$fault" in \
		dns-resolver|sg-nfs|net-latency|inode-exhaustion|stale-nfs|iscsi-acl|app-crashloop|clock-drift) ;; \
		*) echo "Usage: make $$action FAULT=<dns-resolver|sg-nfs|net-latency|inode-exhaustion|stale-nfs|iscsi-acl|app-crashloop|clock-drift> HOST=<storage|client-1|client-2>" >&2; exit 1 ;; \
	esac; \
	case "$$host" in \
		storage|client-1|client-2) ;; \
		*) echo "Usage: make $$action FAULT=<dns-resolver|sg-nfs|net-latency|inode-exhaustion|stale-nfs|iscsi-acl|app-crashloop|clock-drift> HOST=<storage|client-1|client-2>" >&2; exit 1 ;; \
	esac; \
	script="faults/$$fault/$$action.sh"; \
	if [[ ! -f "$$script" ]]; then \
		echo "Error: $$script not found. Usage: make $$action FAULT=<id> HOST=<storage|client-1|client-2>" >&2; \
		exit 1; \
	fi; \
	ip="$$(terraform -chdir=$(TF_DIR) output -json public_ips | python3 -c 'import json, sys; ip = json.load(sys.stdin).get(sys.argv[1], ""); print(ip) if ip else sys.exit(f"No public IP found for {sys.argv[1]}")' "$$host")"; \
	echo "==> $$action $$fault on $$host ($$ip)"; \
	exec ssh $(SSH_OPTS) "ubuntu@$$ip" 'sudo bash -s' < "$$script"
