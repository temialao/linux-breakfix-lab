# app-crashloop

## Summary

Makes `client-1`'s NFS heartbeat file (`/mnt/nfs/heartbeat/client-1`) read-only (`0444`) and restarts `breakfix-app.service`. Because `breakfix-app` runs as `breakfix` (UID 1500) and exits with status `1` when its startup write fails, systemd restarts it until it hits `StartLimitBurst=5` within `StartLimitIntervalSec=60` and stops in `ActiveState=failed` (`Result=start-limit-hit`).

- **Target host:** `client-1` (`client-2` remains healthy as the control).
- **Inject:** `make inject FAULT=app-crashloop HOST=client-1`
- **Revert:** `make revert FAULT=app-crashloop HOST=client-1`

## Evidence

### Healthy

To be captured from the lab.

### Faulty

To be captured from the lab.
