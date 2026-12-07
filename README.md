# linux-breakfix-lab

A small Linux lab for practising infrastructure troubleshooting. Terraform builds a storage server and two clients on AWS, scripts break the environment in realistic ways, and a Python triage tool collects diagnostics and points to the likely cause. Each fault has a short knowledge-base article covering the symptom, how to confirm it, the root cause and the fix.

> **Status:** in progress. Lab and first faults being built now.

## Layout

- `terraform/` – VPC, storage server (NFS and iSCSI), two Linux clients
- `faults/` – scripts that inject each fault, and scripts that undo it
- `triage/` – Python tool that gathers a diagnostic bundle and flags issues
- `kb/` – one article per fault

## Planned faults

| Area | Fault |
|------|-------|
| Networking | Wrong DNS resolver |
| Networking | Security group blocking NFS (port 2049) |
| Networking | Network latency and packet loss |
| Storage | Disk full / inode exhaustion |
| Storage | Stale NFS mount |
| Storage | iSCSI session dropped |
| Linux | Crashed systemd service |
| Linux | Clock drift (time sync stopped) |
