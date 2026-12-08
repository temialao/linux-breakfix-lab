# Faults

Each fault lives in `faults/<id>/` and uses one of the eight fault IDs:

- `dns-resolver`
- `sg-nfs`
- `net-latency`
- `inode-exhaustion`
- `stale-nfs`
- `iscsi-acl`
- `app-crashloop`
- `clock-drift`

## Running faults

Inject or revert a host-side fault with Make:

```bash
make inject FAULT=<id> HOST=<storage|client-1|client-2>
make revert FAULT=<id> HOST=<storage|client-1|client-2>
```

Make validates `FAULT`, `HOST`, and the local script path, looks up the host's public IP from Terraform outputs, and streams the script over SSH to `sudo bash -s`. Nothing is copied to the host.

`make plan` and `make up` accept `NFS_INGRESS=true|false` (default `true`), which sets the Terraform variable `nfs_ingress_enabled` for the NFS rule on `storage`; `faults/sg-nfs/README.md` will give the full inject and revert steps.

## Script contract

Every `faults/<id>/inject.sh` and `faults/<id>/revert.sh` must follow these rules:

- **Bash and strict mode:** start with `#!/usr/bin/env bash` and `set -euo pipefail`, and pass `shellcheck`.
- **Root execution:** scripts run as `root` via `sudo bash -s`.
- **Idempotent:** running `inject.sh` twice or `revert.sh` twice must succeed without error or duplicate state.
- **Clear output:** print what changed (or that the state was already in place).
- **Dynamic interface discovery:** find the primary network interface with `ip route show default` (never hardcode `ens5`).
- **Clean baseline restore:** `revert.sh` must return the host to its healthy baseline.
- **Stdin safety (`main "$@"`):** because the script arrives on `stdin`, wrap the entire script body inside a `main()` function and make `main "$@"` the final line:

```bash
#!/usr/bin/env bash
set -euo pipefail

main() {
  # fault logic here
  :
}

main "$@"
```

Bash parses the whole function definition before running any of it. A command that reads `stdin` cannot swallow the rest of the script, and a truncated SSH transfer runs nothing.

## Per-fault README format

Each `faults/<id>/README.md` documents the fault using real lab evidence only:

1. **Summary:** what breaks, which host is targeted, and how to inject and revert it.
2. **Healthy vs faulty evidence:** exact commands and trimmed output comparing the healthy baseline against the faulty state.
3. **Real lab output only:** every snippet must be captured from the live lab; never invent command output.
