#!/usr/bin/env bash
set -euo pipefail

LOG_FILE="/var/log/lab-setup.log"
mkdir -p "$(dirname "$LOG_FILE")"
exec > >(tee -a "$LOG_FILE") 2>&1

log() {
  printf '[%s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"
}

if (( $# < 1 )) || [[ -z "${1:-}" ]]; then
  log "ERROR: usage: $0 <storage-private-dns> [hostname]"
  exit 1
fi

storage_dns="$1"
client_host="${2:-$(hostname -s)}"
target_iqn="iqn.2026-12.lab.breakfix:storage"
initiator_iqn="iqn.2026-12.lab.breakfix:${client_host}"
iscsi_label="iscsi-${client_host}"

log "Starting client setup for ${client_host} (storage: ${storage_dns})"

# 1. Service user and group breakfix (UID/GID 1500)
if getent group breakfix >/dev/null 2>&1; then
  existing_gid="$(getent group breakfix | cut -d: -f3)"
  if [[ "$existing_gid" != "1500" ]]; then
    log "ERROR: group breakfix exists with GID ${existing_gid}, expected 1500"
    exit 1
  fi
  log "Group breakfix (GID 1500) already present"
else
  groupadd --system --gid 1500 breakfix
  log "Created system group breakfix (GID 1500)"
fi

if id -u breakfix >/dev/null 2>&1; then
  existing_uid="$(id -u breakfix)"
  existing_user_gid="$(id -g breakfix)"
  if [[ "$existing_uid" != "1500" || "$existing_user_gid" != "1500" ]]; then
    log "ERROR: user breakfix exists with ${existing_uid}:${existing_user_gid}, expected 1500:1500"
    exit 1
  fi
  log "User breakfix (1500:1500) already present"
else
  useradd \
    --system \
    --uid 1500 \
    --gid 1500 \
    --no-create-home \
    --home-dir /nonexistent \
    --shell /usr/sbin/nologin \
    breakfix
  log "Created system user breakfix (1500:1500, no home, nologin)"
fi

# 2. Wait up to 10 minutes for storage TCP 2049 (NFS) and 3260 (iSCSI)
check_tcp() {
  local host="$1"
  local port="$2"
  timeout 5 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$host" "$port" 2>/dev/null
}

wait_timeout=600
deadline=$(( $(date +%s) + wait_timeout ))
attempt=0
log "Waiting up to ${wait_timeout}s for ${storage_dns} TCP 2049 and 3260"

while true; do
  if check_tcp "$storage_dns" 2049 && check_tcp "$storage_dns" 3260; then
    log "Storage ${storage_dns} is accepting connections on TCP 2049 and 3260"
    break
  fi
  now="$(date +%s)"
  if (( now >= deadline )); then
    log "ERROR: timed out after ${wait_timeout}s waiting for ${storage_dns} TCP 2049 and 3260"
    exit 1
  fi
  attempt=$(( attempt + 1 ))
  if (( attempt == 1 || attempt % 6 == 0 )); then
    remaining=$(( deadline - now ))
    log "Still waiting for ${storage_dns} TCP 2049 and 3260 (${remaining}s remaining)"
  fi
  sleep 5
done

# 3. NFS mount at /mnt/nfs
if [[ ! -d /mnt/nfs ]]; then
  mkdir -p /mnt/nfs
  log "Created mount point /mnt/nfs"
fi

nfs_fstab_line="${storage_dns}:/srv/nfs/share /mnt/nfs nfs4 nfsvers=4.2,hard,_netdev,nofail 0 0"
if grep -qF "$nfs_fstab_line" /etc/fstab; then
  log "/etc/fstab already contains NFS entry for /mnt/nfs"
else
  printf '%s\n' "$nfs_fstab_line" >> /etc/fstab
  systemctl daemon-reload
  log "Added /etc/fstab entry: ${nfs_fstab_line}"
fi

if mountpoint -q /mnt/nfs; then
  log "/mnt/nfs is already mounted"
else
  mounted=0
  for try in $(seq 1 12); do
    if mount /mnt/nfs; then
      mounted=1
      log "Mounted ${storage_dns}:/srv/nfs/share at /mnt/nfs (attempt ${try})"
      break
    fi
    log "NFS mount attempt ${try}/12 failed; retrying in 5s"
    sleep 5
  done
  if (( mounted == 0 )); then
    log "ERROR: failed to mount ${storage_dns}:/srv/nfs/share at /mnt/nfs after 12 attempts"
    exit 1
  fi
fi

# 4. iSCSI initiator identity, discovery, login, filesystem and mount
initiator_file="/etc/iscsi/initiatorname.iscsi"
initiator_line="InitiatorName=${initiator_iqn}"
current_initiator=""
if [[ -f "$initiator_file" ]]; then
  current_initiator="$(grep -E '^InitiatorName=' "$initiator_file" | head -n1 || true)"
fi

if [[ "$current_initiator" == "$initiator_line" ]]; then
  log "${initiator_file} already sets ${initiator_line}"
  systemctl enable --now iscsid
else
  printf '%s\n' "$initiator_line" > "$initiator_file"
  systemctl enable iscsid
  systemctl restart iscsid
  log "Wrote ${initiator_line} to ${initiator_file} and restarted iscsid"
fi

systemctl enable open-iscsi.service
log "Enabled open-iscsi.service"

discovered=0
for try in $(seq 1 12); do
  if iscsiadm -m discovery -t sendtargets -p "${storage_dns}:3260"; then
    discovered=1
    log "Discovered iSCSI targets on ${storage_dns}:3260 (attempt ${try})"
    break
  fi
  log "iSCSI discovery attempt ${try}/12 failed; retrying in 5s"
  sleep 5
done
if (( discovered == 0 )); then
  log "ERROR: iSCSI discovery on ${storage_dns}:3260 failed after 12 attempts"
  exit 1
fi

iscsiadm -m node -T "$target_iqn" -o update -n node.startup -v automatic
log "Set node.startup=automatic for ${target_iqn}"

sessions="$(iscsiadm -m session 2>/dev/null || true)"
if grep -Fq "$target_iqn" <<< "$sessions"; then
  log "Already logged into iSCSI target ${target_iqn}"
else
  logged_in=0
  for try in $(seq 1 12); do
    set +e
    iscsiadm -m node -T "$target_iqn" --login
    rc=$?
    set -e
    if (( rc == 0 || rc == 15 )); then
      logged_in=1
      log "Logged into iSCSI target ${target_iqn} (attempt ${try}, rc=${rc})"
      break
    fi
    log "iSCSI login attempt ${try}/12 failed (rc=${rc}); retrying in 5s"
    sleep 5
  done
  if (( logged_in == 0 )); then
    log "ERROR: iSCSI login to ${target_iqn} failed after 12 attempts"
    exit 1
  fi
fi

# Wait for stable by-path symlink for LUN 0; never use /dev/sdX
shopt -s nullglob
links=()
iscsi_deadline=$(( $(date +%s) + 60 ))
while true; do
  udevadm settle
  links=(/dev/disk/by-path/ip-*-iscsi-iqn.2026-12.lab.breakfix:storage-lun-0)
  if (( ${#links[@]} > 0 )); then
    break
  fi
  if (( $(date +%s) >= iscsi_deadline )); then
    break
  fi
  sleep 2
done

if (( ${#links[@]} != 1 )); then
  log "ERROR: expected exactly 1 iSCSI LUN 0 by-path link, found ${#links[@]}: ${links[*]:-none}"
  exit 1
fi

iscsi_dev="${links[0]}"
log "Selected iSCSI block device: ${iscsi_dev}"

if [[ -z "$(blkid "$iscsi_dev" 2>/dev/null || true)" ]]; then
  mkfs.ext4 -L "$iscsi_label" "$iscsi_dev"
  udevadm settle
  log "Formatted ${iscsi_dev} as ext4 with label ${iscsi_label}"
else
  fs_type="$(blkid -o value -s TYPE "$iscsi_dev" 2>/dev/null || echo "unknown")"
  fs_label="$(blkid -o value -s LABEL "$iscsi_dev" 2>/dev/null || echo "none")"
  log "iSCSI device ${iscsi_dev} already has signature (type=${fs_type}, label=${fs_label}); skipping mkfs"
fi

if [[ ! -d /mnt/iscsi ]]; then
  mkdir -p /mnt/iscsi
  log "Created mount point /mnt/iscsi"
fi

iscsi_fstab_line="LABEL=${iscsi_label} /mnt/iscsi ext4 _netdev,nofail 0 0"
if grep -qE "^LABEL=${iscsi_label}[[:space:]]+/mnt/iscsi[[:space:]]" /etc/fstab; then
  log "/etc/fstab already contains ${iscsi_label} entry for /mnt/iscsi"
else
  printf '%s\n' "$iscsi_fstab_line" >> /etc/fstab
  systemctl daemon-reload
  log "Added /etc/fstab entry: ${iscsi_fstab_line}"
fi

if mountpoint -q /mnt/iscsi; then
  log "/mnt/iscsi is already mounted"
else
  udevadm settle
  mount /mnt/iscsi
  log "Mounted LABEL=${iscsi_label} (${iscsi_dev}) at /mnt/iscsi"
fi

# 5. Enable and start breakfix-app after both mounts are in place
systemctl daemon-reload
systemctl enable breakfix-app.service
systemctl restart breakfix-app.service
log "Enabled and started breakfix-app.service"

log "Client setup complete for ${client_host}"
