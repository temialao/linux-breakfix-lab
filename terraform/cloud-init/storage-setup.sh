#!/usr/bin/env bash
set -euo pipefail

LOG_FILE="/var/log/lab-setup.log"
mkdir -p "$(dirname "$LOG_FILE")"
exec > >(tee -a "$LOG_FILE") 2>&1

log() {
  printf '[%s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"
}

log "Starting storage host setup"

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

# 2. Data volume: locate single non-root EBS disk, format only if empty, mount at /srv/nfs
root_source="$(findmnt -no SOURCE /)"
root_pkname="$(lsblk -no PKNAME "$root_source" | head -n1)"
if [[ -n "$root_pkname" ]]; then
  root_disk="/dev/${root_pkname}"
else
  root_disk="$root_source"
fi

mapfile -t candidates < <(
  lsblk -dnpo NAME,TYPE | awk -v root="$root_disk" '$2 == "disk" && $1 != root { print $1 }'
)

if (( ${#candidates[@]} != 1 )); then
  log "ERROR: expected exactly 1 non-root candidate disk (root disk: ${root_disk}), found ${#candidates[@]}: ${candidates[*]:-none}"
  exit 1
fi

data_disk="${candidates[0]}"
log "Selected data disk: ${data_disk} (root disk: ${root_disk})"

if [[ ! -b "$data_disk" ]]; then
  log "ERROR: selected data disk ${data_disk} is not a block device"
  exit 1
fi

if [[ -z "$(blkid "$data_disk" 2>/dev/null || true)" ]]; then
  mkfs.ext4 -N 4096 -L nfsdata "$data_disk"
  udevadm settle
  log "Formatted ${data_disk} as ext4 with 4096 inodes and label nfsdata"
else
  fs_type="$(blkid -o value -s TYPE "$data_disk" 2>/dev/null || echo "unknown")"
  fs_label="$(blkid -o value -s LABEL "$data_disk" 2>/dev/null || echo "none")"
  log "Data disk ${data_disk} already has signature (type=${fs_type}, label=${fs_label}); skipping mkfs"
fi

if [[ ! -d /srv/nfs ]]; then
  mkdir -p /srv/nfs
  log "Created mount point /srv/nfs"
fi

fstab_line="LABEL=nfsdata /srv/nfs ext4 defaults,nofail 0 2"
if grep -qE '^LABEL=nfsdata[[:space:]]+/srv/nfs[[:space:]]' /etc/fstab; then
  log "/etc/fstab already contains LABEL=nfsdata entry for /srv/nfs"
else
  printf '%s\n' "$fstab_line" >> /etc/fstab
  systemctl daemon-reload
  log "Added /etc/fstab entry: ${fstab_line}"
fi

if mountpoint -q /srv/nfs; then
  log "/srv/nfs is already mounted"
else
  mount /srv/nfs
  log "Mounted LABEL=nfsdata (${data_disk}) at /srv/nfs"
fi

install -d -o root -g root -m 0755 /srv/nfs/share
install -d -o 1500 -g 1500 -m 0775 /srv/nfs/share/heartbeat
log "Ensured /srv/nfs/share (root:root 0755) and /srv/nfs/share/heartbeat (1500:1500 0775)"

# 3. NFS export
mkdir -p /etc/exports.d
exports_file="/etc/exports.d/lab.exports"
exports_line="/srv/nfs/share 10.20.1.0/24(rw,sync,no_subtree_check)"

if [[ -f "$exports_file" ]] && [[ "$(cat "$exports_file")" == "$exports_line" ]]; then
  log "${exports_file} already up to date"
else
  printf '%s\n' "$exports_line" > "$exports_file"
  log "Wrote NFS export config to ${exports_file}"
fi

systemctl enable --now nfs-server
exportfs -ra
log "Enabled nfs-server and reloaded exports with exportfs -ra"

# 4. iSCSI target (non-interactive rebuild from scratch)
target_unit="$(systemctl list-unit-files target.service --no-legend 2>/dev/null || true)"
if grep -q '^target\.service' <<< "$target_unit"; then
  systemctl disable --now target.service || true
  log "Disabled target.service to avoid boot clash with rtslib-fb-targetctl.service"
fi

iscsi_dir="/var/lib/breakfix-iscsi"
target_iqn="iqn.2026-12.lab.breakfix:storage"
mkdir -p "$iscsi_dir"

targetcli clearconfig confirm=True
targetcli set global auto_add_mapped_luns=false
targetcli set global auto_add_default_portal=false

for client in client-1 client-2; do
  img="${iscsi_dir}/${client}.img"
  if [[ -f "$img" ]]; then
    targetcli /backstores/fileio create "name=${client}" "file_or_dev=${img}"
    log "Attached existing iSCSI fileio backstore ${client} (${img})"
  else
    targetcli /backstores/fileio create "name=${client}" "file_or_dev=${img}" size=1G sparse=true
    log "Created 1 GiB sparse iSCSI fileio backstore ${client} (${img})"
  fi
done

targetcli /iscsi create "$target_iqn"
targetcli "/iscsi/${target_iqn}/tpg1" set attribute authentication=0
targetcli "/iscsi/${target_iqn}/tpg1/luns" create /backstores/fileio/client-1 lun=0
targetcli "/iscsi/${target_iqn}/tpg1/luns" create /backstores/fileio/client-2 lun=1

targetcli "/iscsi/${target_iqn}/tpg1/acls" create iqn.2026-12.lab.breakfix:client-1
targetcli "/iscsi/${target_iqn}/tpg1/acls/iqn.2026-12.lab.breakfix:client-1" create mapped_lun=0 tpg_lun_or_backstore=/backstores/fileio/client-1

targetcli "/iscsi/${target_iqn}/tpg1/acls" create iqn.2026-12.lab.breakfix:client-2
targetcli "/iscsi/${target_iqn}/tpg1/acls/iqn.2026-12.lab.breakfix:client-2" create mapped_lun=0 tpg_lun_or_backstore=/backstores/fileio/client-2

targetcli "/iscsi/${target_iqn}/tpg1/portals" create 0.0.0.0 3260

targetcli saveconfig
systemctl enable rtslib-fb-targetctl.service
log "Configured iSCSI target ${target_iqn}, saved config, and enabled rtslib-fb-targetctl.service"

log "Storage host setup complete"
