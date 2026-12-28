#!/usr/bin/env python3
"""Container entrypoint: starts the HTTP upload relay and QEMU running Shrine (pure TCG)."""

from __future__ import annotations

import os
import signal
import subprocess
import sys
import time
import urllib.request
from pathlib import Path


def wait_http(url: str, timeout: float = 15.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            with urllib.request.urlopen(url, timeout=2) as resp:
                if resp.status == 200:
                    return
        except Exception:
            time.sleep(0.25)
    raise RuntimeError(f"Relay failed to start at {url}")


def main() -> int:
    mode = os.environ.get("PUTGD_MODE", "live").strip().lower()
    relay_port = int(os.environ.get("PUTGD_RELAY_PORT", "8080"))
    vnc_display = os.environ.get("PUTGD_VNC_DISPLAY", ":0")
    qmp_sock = os.environ.get("PUTGD_QMP_SOCK", "/var/tmp/putgd/qmp.sock")
    output_dir = os.environ.get("PUTGD_OUTPUT_DIR", "/var/tmp/putgd/uploads")
    artifacts_dir = os.environ.get("PUTGD_ARTIFACTS_DIR", "/var/tmp/putgd/artifacts")
    shrine_iso = os.environ.get("PUTGD_SHRINE_ISO", "/opt/putgd/iso/Shrine.iso")
    src_iso = os.environ.get("PUTGD_SRC_ISO", "/opt/putgd/iso/putgd-src.iso")
    ram_mb = os.environ.get("PUTGD_RAM_MB", "512")

    Path(qmp_sock).parent.mkdir(parents=True, exist_ok=True)
    Path(output_dir).mkdir(parents=True, exist_ok=True)
    Path(artifacts_dir).mkdir(parents=True, exist_ok=True)
    if os.path.exists(qmp_sock):
        os.unlink(qmp_sock)

    relay_cmd = [
        sys.executable,
        "-u",
        "/opt/putgd/putgd_relay.py",
        "--host",
        "0.0.0.0",
        "--port",
        str(relay_port),
        "--output-dir",
        output_dir,
        "--public-base",
        f"http://10.0.2.2:{relay_port}",
        "--src-dir",
        "/opt/putgd/src",
    ]
    relay_proc = subprocess.Popen(relay_cmd)

    qemu_cmd = [
        "qemu-system-x86_64",
        "-machine",
        "pc,accel=tcg",
        "-cpu",
        "qemu64",
        "-m",
        ram_mb,
        "-smp",
        "2",
        "-vga",
        "std",
        "-vnc",
        f"0.0.0.0{vnc_display}",
        "-qmp",
        f"unix:{qmp_sock},server,nowait",
        "-netdev",
        "user,id=u1",
        "-device",
        "pcnet,netdev=u1",
        "-serial",
        "tcp:127.0.0.1:7770,server,nowait",
        "-drive",
        f"file={shrine_iso},media=cdrom,readonly=on,index=0",
        "-drive",
        f"file={src_iso},media=cdrom,readonly=on,index=1",
        "-boot",
        "d",
    ]

    qemu_proc: subprocess.Popen[bytes] | None = None

    def shutdown(_signum: int, _frame: object) -> None:
        for proc in (qemu_proc, relay_proc):
            if proc and proc.poll() is None:
                proc.terminate()
        sys.exit(0)

    signal.signal(signal.SIGTERM, shutdown)
    signal.signal(signal.SIGINT, shutdown)

    try:
        wait_http(f"http://127.0.0.1:{relay_port}/healthz")
        print(f"[entrypoint] starting QEMU Shrine (mode={mode}, vnc=0.0.0.0{vnc_display})", flush=True)
        qemu_proc = subprocess.Popen(qemu_cmd)

        if mode == "e2e":
            rc = subprocess.call(
                [
                    sys.executable,
                    "-u",
                    "/opt/putgd/qmp_driver.py",
                    "--qmp-sock",
                    qmp_sock,
                    "--relay-url",
                    f"http://127.0.0.1:{relay_port}",
                    "--artifacts-dir",
                    artifacts_dir,
                ]
            )
            return rc

        # Live mode: run until QEMU exits or container receives SIGTERM
        return qemu_proc.wait()
    finally:
        for proc in (qemu_proc, relay_proc):
            if proc and proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()


if __name__ == "__main__":
    raise SystemExit(main())
