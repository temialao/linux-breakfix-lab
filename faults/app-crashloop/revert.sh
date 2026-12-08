#!/usr/bin/env bash
set -euo pipefail

main() {
  local service="breakfix-app.service"
  local host hb_file old_mode new_mode active_state result http_code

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
  http_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:8080/health 2>/dev/null || true)"

  if [[ "$old_mode" == "0644" && "$active_state" == "active" && "$http_code" == "200" ]]; then
    echo "Host ${host} is already healthy: ${hb_file} mode=${old_mode}, ${service} ActiveState=${active_state}, /health HTTP ${http_code}. No changes made."
    exit 0
  fi

  if [[ "$old_mode" != "0644" ]]; then
    runuser -u breakfix -- chmod 0644 "$hb_file"
    new_mode="$(stat -c '%04a' "$hb_file")"
    echo "${hb_file}: mode ${old_mode} -> ${new_mode}"
  else
    echo "${hb_file}: mode unchanged (already 0644)"
  fi

  systemctl reset-failed "$service"
  systemctl restart "$service"
  echo "Ran systemctl reset-failed and systemctl restart on ${service}"

  echo "Waiting up to 30s for http://127.0.0.1:8080/health to return HTTP 200..."
  local healthy=0
  for _ in $(seq 1 30); do
    http_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:8080/health 2>/dev/null || true)"
    if [[ "$http_code" == "200" ]]; then
      healthy=1
      break
    fi
    sleep 1
  done

  active_state="$(systemctl show -p ActiveState --value "$service")"
  result="$(systemctl show -p Result --value "$service")"

  echo "${service}: ActiveState=${active_state} Result=${result}, /health HTTP ${http_code:-none}"

  if (( healthy == 0 )); then
    echo "Error: http://127.0.0.1:8080/health did not return HTTP 200 within 30s." >&2
    exit 1
  fi
}

main "$@"
