#!/usr/bin/env bash
set -euo pipefail

main() {
  local service="breakfix-app.service"
  local host hb_file old_mode new_mode active_state result

  if ! systemctl cat "$service" >/dev/null 2>&1; then
    echo "Error: ${service} does not exist on this host (app-crashloop runs on a client host, not storage)." >&2
    exit 1
  fi

  if ! mountpoint -q /mnt/nfs; then
    echo "Error: /mnt/nfs is not mounted." >&2
    exit 1
  fi

  host="$(hostname -s)"
  hb_file="/mnt/nfs/heartbeat/${host}"
  if [[ ! -f "$hb_file" ]]; then
    echo "Error: heartbeat file ${hb_file} does not exist." >&2
    exit 1
  fi

  old_mode="$(stat -c '%04a' "$hb_file")"
  active_state="$(systemctl show -p ActiveState --value "$service")"
  result="$(systemctl show -p Result --value "$service")"

  if [[ "$old_mode" == "0444" && "$active_state" == "failed" && "$result" == "start-limit-hit" ]]; then
    echo "Fault app-crashloop already in place on ${host}: ${hb_file} mode=${old_mode}, ${service} ActiveState=${active_state} Result=${result}."
    exit 0
  fi

  if [[ "$old_mode" != "0444" ]]; then
    runuser -u breakfix -- chmod 0444 "$hb_file"
    new_mode="$(stat -c '%04a' "$hb_file")"
    echo "${hb_file}: mode ${old_mode} -> ${new_mode}"
  else
    echo "${hb_file}: mode unchanged (already 0444)"
  fi

  systemctl reset-failed "$service"
  systemctl restart "$service"
  echo "Ran systemctl reset-failed and systemctl restart on ${service}"

  echo "Waiting up to 30s for ${service} to reach Result=start-limit-hit..."
  local reached=0
  for _ in $(seq 1 30); do
    active_state="$(systemctl show -p ActiveState --value "$service")"
    result="$(systemctl show -p Result --value "$service")"
    if [[ "$active_state" == "failed" && "$result" == "start-limit-hit" ]]; then
      reached=1
      break
    fi
    sleep 1
  done

  echo "${service}: ActiveState=${active_state} Result=${result}"

  if (( reached == 0 )); then
    echo "Error: ${service} did not reach Result=start-limit-hit within 30s." >&2
    exit 1
  fi
}

main "$@"
