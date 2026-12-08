#!/usr/bin/env python3
"""Heartbeat service for the linux-breakfix-lab client hosts.

Two design choices shape this script:
1. Heartbeat writes run in a background thread because a write to a hard NFS
   mount blocks indefinitely when the server is unreachable; the HTTP /health
   endpoint must stay responsive and return 503 while that happens.
2. The first write runs during startup (with a 5-second wait) and exits with
   status 1 on immediate errors (such as permission denied or a missing
   directory), so a permission fault drives systemd into a crash loop and
   start-limit-hit.
"""

from __future__ import annotations

from datetime import datetime, timezone
import errno
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
import signal
import socket
import sys
import threading
import time

HEARTBEAT_DIR = "/mnt/nfs/heartbeat"
WRITE_INTERVAL_S = 10.0
HEALTHY_MAX_AGE_S = 30.0
STARTUP_TIMEOUT_S = 5.0
LISTEN_HOST = "0.0.0.0"
LISTEN_PORT = 8080


def log(message: str) -> None:
    ts = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    print(f"[{ts}] {message}", flush=True)


def format_error(exc: BaseException) -> str:
    if isinstance(exc, OSError) and exc.errno is not None:
        code = errno.errorcode.get(exc.errno, "UNKNOWN")
        return f"errno={exc.errno} ({code}): {exc.strerror or exc}"
    return f"{type(exc).__name__}: {exc}"


class HeartbeatState:
    def __init__(self, hostname: str) -> None:
        self.hostname = hostname
        self._lock = threading.Lock()
        self.last_ok_mono: float | None = None
        self.last_ok_utc: str | None = None
        self.last_error: str | None = None
        self.in_failure = False
        self.startup_error: str | None = None

    def record_success(self, utc_ts: str) -> bool:
        with self._lock:
            recovered = self.in_failure
            self.last_ok_mono = time.monotonic()
            self.last_ok_utc = utc_ts
            self.last_error = None
            self.in_failure = False
            return recovered

    def record_error(self, err_msg: str, is_startup: bool = False) -> None:
        with self._lock:
            self.last_error = err_msg
            self.in_failure = True
            if is_startup:
                self.startup_error = err_msg

    def record_startup_blocked(self) -> None:
        with self._lock:
            if self.last_error is None:
                self.last_error = f"heartbeat write blocked (>{STARTUP_TIMEOUT_S:.0f}s)"
            self.in_failure = True

    def health_snapshot(self) -> tuple[bool, dict[str, object]]:
        now = time.monotonic()
        with self._lock:
            age_s = (
                round(now - self.last_ok_mono, 2)
                if self.last_ok_mono is not None
                else None
            )
            healthy = (
                self.last_ok_mono is not None
                and (now - self.last_ok_mono) < HEALTHY_MAX_AGE_S
            )
            if healthy:
                return True, {
                    "status": "ok",
                    "host": self.hostname,
                    "last_write_utc": self.last_ok_utc,
                    "last_write_age_s": age_s,
                }
            return False, {
                "status": "unhealthy",
                "host": self.hostname,
                "last_write_utc": self.last_ok_utc,
                "last_write_age_s": age_s,
                "last_error": self.last_error,
            }


def write_heartbeat(path: str, hostname: str) -> str:
    utc_ts = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(f"{utc_ts} {hostname}\n")
        fh.flush()
        os.fsync(fh.fileno())
    return utc_ts


class ReusableThreadingHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True


def make_handler(state: HeartbeatState) -> type[BaseHTTPRequestHandler]:
    class HealthHandler(BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            if self.path != "/health":
                self._send_json(404, {"error": "not found"})
                return

            healthy, payload = state.health_snapshot()
            self._send_json(200 if healthy else 503, payload)

        def _send_json(self, status_code: int, payload: dict[str, object]) -> None:
            body = (json.dumps(payload) + "\n").encode("utf-8")
            self.send_response(status_code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, format: str, *args: object) -> None:  # noqa: A002
            return

    return HealthHandler


def main() -> int:
    hostname = socket.gethostname().split(".")[0]
    heartbeat_path = os.path.join(HEARTBEAT_DIR, hostname)
    state = HeartbeatState(hostname)
    stop_event = threading.Event()

    log(
        f"Starting breakfix-app on {hostname}; heartbeat={heartbeat_path}, "
        f"listen={LISTEN_HOST}:{LISTEN_PORT}"
    )

    def attempt_write(is_startup: bool = False) -> None:
        try:
            utc_ts = write_heartbeat(heartbeat_path, hostname)
        except Exception as exc:  # noqa: BLE001
            err_msg = format_error(exc)
            state.record_error(err_msg, is_startup=is_startup)
            log(f"ERROR: heartbeat write to {heartbeat_path} failed: {err_msg}")
            return

        if state.record_success(utc_ts):
            log(f"Recovered: heartbeat write to {heartbeat_path} succeeded")

    startup_thread = threading.Thread(
        target=attempt_write,
        kwargs={"is_startup": True},
        name="heartbeat-startup",
        daemon=True,
    )
    startup_thread.start()
    startup_thread.join(timeout=STARTUP_TIMEOUT_S)

    if startup_thread.is_alive():
        state.record_startup_blocked()
        log(
            f"WARNING: initial heartbeat write to {heartbeat_path} still blocked "
            f"after {STARTUP_TIMEOUT_S:.0f}s; starting HTTP server anyway"
        )
    elif state.startup_error is not None:
        log("Startup heartbeat check failed; exiting with status 1")
        return 1

    def writer_loop() -> None:
        if startup_thread.is_alive():
            startup_thread.join()
        while not stop_event.wait(WRITE_INTERVAL_S):
            attempt_write()

    writer_thread = threading.Thread(
        target=writer_loop,
        name="heartbeat-writer",
        daemon=True,
    )
    writer_thread.start()

    server = ReusableThreadingHTTPServer(
        (LISTEN_HOST, LISTEN_PORT), make_handler(state)
    )

    def handle_signal(signum: int, _frame: object) -> None:
        log(f"Received signal {signum}; shutting down")
        stop_event.set()
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGINT, handle_signal)

    try:
        server.serve_forever()
    finally:
        stop_event.set()
        server.server_close()

    return 0


if __name__ == "__main__":
    sys.exit(main())
