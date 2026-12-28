#!/usr/bin/env python3
"""QMP controller and automated end-to-end Shrine verification driver."""

from __future__ import annotations

import argparse
import json
import os
import socket
import sys
import time
import urllib.request
from pathlib import Path
from typing import Any

from PIL import Image

# Printable ASCII -> (QKeyCode, needs_shift)
ASCII_TO_QKEY: dict[str, tuple[str, bool]] = {
    " ": ("spc", False),
    "\n": ("ret", False),
    "\t": ("tab", False),
    "-": ("minus", False),
    "_": ("minus", True),
    "=": ("equal", False),
    "+": ("equal", True),
    "[": ("bracket_left", False),
    "{": ("bracket_left", True),
    "]": ("bracket_right", False),
    "}": ("bracket_right", True),
    "\\": ("backslash", False),
    "|": ("backslash", True),
    ";": ("semicolon", False),
    ":": ("semicolon", True),
    "'": ("apostrophe", False),
    '"': ("apostrophe", True),
    ",": ("comma", False),
    "<": ("comma", True),
    ".": ("dot", False),
    ">": ("dot", True),
    "/": ("slash", False),
    "?": ("slash", True),
    "`": ("grave_accent", False),
    "~": ("grave_accent", True),
    "!": ("1", True),
    "@": ("2", True),
    "#": ("3", True),
    "$": ("4", True),
    "%": ("5", True),
    "^": ("6", True),
    "&": ("7", True),
    "*": ("8", True),
    "(": ("9", True),
    ")": ("0", True),
}
for _c in "abcdefghijklmnopqrstuvwxyz":
    ASCII_TO_QKEY[_c] = (_c, False)
    ASCII_TO_QKEY[_c.upper()] = (_c, True)
for _d in "0123456789":
    ASCII_TO_QKEY[_d] = (_d, False)


class QmpClient:
    def __init__(self, sock_path: str, timeout: float = 30.0) -> None:
        self.sock_path = sock_path
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(timeout)
        self.sock.connect(sock_path)
        self.rfile = self.sock.makefile("r", encoding="utf-8")
        greeting = json.loads(self.rfile.readline())
        if "QMP" not in greeting:
            raise RuntimeError(f"Unexpected QMP greeting: {greeting}")
        self.execute("qmp_capabilities")

    def close(self) -> None:
        try:
            self.rfile.close()
        finally:
            self.sock.close()

    def execute(self, cmd: str, arguments: dict[str, Any] | None = None) -> dict[str, Any]:
        req: dict[str, Any] = {"execute": cmd}
        if arguments is not None:
            req["arguments"] = arguments
        self.sock.sendall((json.dumps(req) + "\n").encode("utf-8"))
        while True:
            line = self.rfile.readline()
            if not line:
                raise RuntimeError("QMP connection closed unexpectedly")
            msg = json.loads(line)
            if "event" in msg:
                continue
            if "error" in msg:
                raise RuntimeError(f"QMP error for {cmd}: {msg['error']}")
            return msg

    def send_keys(self, qkeys: list[str], hold_ms: int = 35) -> None:
        self.execute(
            "send-key",
            {
                "keys": [{"type": "qcode", "data": k} for k in qkeys],
                "hold-time": hold_ms,
            },
        )

    def type_text(self, text: str, char_delay: float = 0.06) -> None:
        for ch in text:
            if ch not in ASCII_TO_QKEY:
                raise ValueError(f"Unsupported character for QMP typing: {ch!r}")
            qcode, shift = ASCII_TO_QKEY[ch]
            if shift:
                self.send_keys(["shift", qcode])
            else:
                self.send_keys([qcode])
            time.sleep(char_delay)

    def screendump(self, png_path: Path) -> Image.Image:
        ppm_path = png_path.with_suffix(".ppm")
        self.execute("screendump", {"filename": str(ppm_path)})
        img = Image.open(ppm_path).convert("RGB")
        png_path.parent.mkdir(parents=True, exist_ok=True)
        img.save(png_path, format="PNG")
        if ppm_path.exists():
            ppm_path.unlink()
        return img


def wait_for_qmp(sock_path: str, timeout: float = 60.0) -> QmpClient:
    deadline = time.monotonic() + timeout
    last_err: Exception | None = None
    while time.monotonic() < deadline:
        if os.path.exists(sock_path):
            try:
                return QmpClient(sock_path)
            except OSError as exc:
                last_err = exc
        time.sleep(0.5)
    raise RuntimeError(f"Timed out waiting for QMP socket {sock_path}: {last_err}")


def wait_for_graphical_boot(qmp: QmpClient, scratch_dir: Path, timeout: float = 150.0) -> Image.Image:
    """Wait until Shrine finishes Once.HC boot (PalUbuntu palette + DHCP prompt ready)."""
    deadline = time.monotonic() + timeout
    probe = scratch_dir / "_boot_probe.png"
    seen_ready = False
    while time.monotonic() < deadline:
        img = qmp.screendump(probe)
        w, h = img.size
        colors = img.getcolors(maxcolors=256)
        unique_colors = len(colors) if colors is not None else 256
        # Before Once.HC runs PalUbuntu.HC, TempleOS background is pure white (255,255,255).
        # Once PalUbuntu.HC + Netcfg finish, the background is warm off-white (~236,236,236)
        # and at least 6 distinct colors are rendered on the desktop.
        bg_px = img.getpixel((100, 360))
        ubuntu_palette_active = (200 <= bg_px[0] <= 248 and 200 <= bg_px[1] <= 248 and 200 <= bg_px[2] <= 248)
        if w == 640 and h == 480 and ubuntu_palette_active and unique_colors >= 6:
            if seen_ready:
                return img
            seen_ready = True
            time.sleep(3.0)
        else:
            seen_ready = False
            time.sleep(2.0)
    raise RuntimeError("Timed out waiting for Shrine 640x480 VGA desktop (PalUbuntu + Netcfg)")


def fetch_relay_status(relay_url: str) -> dict[str, Any]:
    with urllib.request.urlopen(f"{relay_url}/status.json", timeout=10) as resp:
        return json.loads(resp.read().decode("utf-8"))


def wait_for_upload(relay_url: str, min_count: int = 1, timeout: float = 120.0) -> dict[str, Any]:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            st = fetch_relay_status(relay_url)
            if len(st.get("uploads", [])) >= min_count:
                return st["uploads"][-1]
        except Exception:
            pass
        time.sleep(1.5)
    raise RuntimeError(f"Timed out waiting for SnailNet upload to {relay_url}/upload")


def verify_uploaded_png(
    uploaded_path: Path,
    before_redact_img: Image.Image,
    expected_redacts_min: int,
    record: dict[str, Any],
) -> dict[str, Any]:
    """Decode uploaded PNG with Pillow and verify dimensions, colors, and blacked-out redaction pixels."""
    img_raw = Image.open(uploaded_path)
    if img_raw.format != "PNG":
        raise AssertionError(f"Expected PNG format, got {img_raw.format}")
    if img_raw.size != (640, 480):
        raise AssertionError(f"Expected 640x480 PNG, got {img_raw.size}")
    if img_raw.mode != "P":
        raise AssertionError(f"Expected 4-bit indexed mode 'P', got {img_raw.mode}")

    # Load palette index 0 RGB (Shrine's BLACK color in active palette, e.g. PalUbuntu #2e3436)
    palette = img_raw.getpalette() or []
    black_rgb = tuple(palette[0:3]) if len(palette) >= 3 else (0, 0, 0)
    rgb = img_raw.convert("RGB")
    colors = rgb.getcolors(maxcolors=256)
    unique_colors = len(colors) if colors is not None else 256
    if unique_colors < 4:
        raise AssertionError(f"Uploaded PNG looks blank ({unique_colors} unique colors)")

    # Verify at least one horizontal 8px-tall solid BLACK (index 0) redaction bar
    # exists in the uploaded PNG where the pre-redaction screen had non-black text pixels!
    pix_idx = img_raw.load()
    before_rgb = before_redact_img.convert("RGB").load()
    after_rgb = rgb.load()

    redacted_bars = 0
    changed_to_black_pixels = 0
    for row_cell in range(2, 58):
        y0 = row_cell * 8
        run = 0
        for col_cell in range(0, 80):
            x0 = col_cell * 8
            cell_all_zero = True
            cell_changed = 0
            for dy in range(8):
                for dx in range(8):
                    if pix_idx[x0 + dx, y0 + dy] != 0:
                        cell_all_zero = False
                        break
                    if before_rgb[x0 + dx, y0 + dy] != after_rgb[x0 + dx, y0 + dy]:
                        cell_changed += 1
                if not cell_all_zero:
                    break
            if cell_all_zero and cell_changed >= 6:
                run += 1
                changed_to_black_pixels += cell_changed
            else:
                if run >= 8:
                    redacted_bars += 1
                run = 0
        if run >= 8:
            redacted_bars += 1

    if int(record.get("redacted", 0)) < expected_redacts_min:
        raise AssertionError(
            f"Expected at least {expected_redacts_min} redacted spans in X-PutGD-Redacted, got {record.get('redacted')}"
        )
    if redacted_bars < 1 or changed_to_black_pixels < 64:
        raise AssertionError(
            f"Redaction pixels not found in uploaded PNG (bars={redacted_bars}, changed_px={changed_to_black_pixels})"
        )

    return {
        "size": list(img_raw.size),
        "mode": img_raw.mode,
        "unique_colors": unique_colors,
        "palette_black_rgb": list(black_rgb),
        "redacted_bars": redacted_bars,
        "changed_to_black_pixels": changed_to_black_pixels,
        "reported_redacted": record.get("redacted"),
        "bytes": record.get("bytes"),
        "sha256": record.get("sha256"),
    }


class MfaClient:
    """Minimalist File Access (Mfa) client over QEMU COM1 TCP socket (port 7770)."""

    def __init__(self, host: str = "127.0.0.1", port: int = 7770, timeout: float = 45.0) -> None:
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.sock.settimeout(timeout)
        self.sock.connect((host, port))

    def close(self) -> None:
        self.sock.close()

    def _send_line(self, line: str) -> None:
        self.sock.sendall((line + "\n").encode("ascii"))

    def _read_line(self) -> str:
        buf = bytearray()
        while True:
            ch = self.sock.recv(1)
            if not ch:
                raise RuntimeError("Mfa TCP connection closed unexpectedly")
            if ch == b"\n":
                return buf.decode("ascii", errors="replace").rstrip("\r")
            buf.extend(ch)

    def ping(self) -> None:
        self._send_line("?")
        reply = self._read_line()
        if reply != "!":
            raise RuntimeError(f"Unexpected Mfa ping reply: {reply!r}")

    def wait_ready(self, timeout: float = 30.0) -> None:
        deadline = time.monotonic() + timeout
        self.sock.settimeout(2.0)
        while time.monotonic() < deadline:
            try:
                self._send_line("?")
                if self._read_line() == "!":
                    self.sock.settimeout(30.0)
                    return
            except OSError:
                time.sleep(0.5)
        raise RuntimeError("Timed out waiting for Mfa handshake on COM1")

    def command(self, cmd: str) -> None:
        self.ping()
        self._send_line("'" + cmd)

    def put_file(self, guest_path: str, local_path: Path) -> None:
        data = local_path.read_bytes()
        self.ping()
        self._send_line("P" + guest_path)
        time.sleep(0.05)
        self._send_line("S" + str(len(data)))
        time.sleep(0.1)
        chunk_size = 8
        for off in range(0, len(data), chunk_size):
            self.sock.sendall(data[off : off + chunk_size])
            time.sleep(0.006)
        # Confirm Mfa finished writing and returned to command loop
        self.ping()


def run_e2e(qmp_sock: str, relay_url: str, artifacts_dir: Path, src_dir: Path, mfa_port: int = 7770) -> int:
    artifacts_dir.mkdir(parents=True, exist_ok=True)
    print(f"[e2e] connecting to QMP at {qmp_sock}", flush=True)
    qmp = wait_for_qmp(qmp_sock)
    try:
        print("[e2e] waiting for Shrine 640x480 VGA desktop...", flush=True)
        wait_for_graphical_boot(qmp, artifacts_dir)
        time.sleep(4.0)

        # Shrine live CD prompts: "Install onto hard drive (y or n)?" and "Take Tour(y or n)?"
        qmp.screendump(artifacts_dir / "00-boot-prompt.png")
        print("[e2e] answering live-CD prompts (n, n) to reach Lsh...", flush=True)
        qmp.type_text("n", char_delay=0.1)
        time.sleep(2.5)
        qmp.type_text("n", char_delay=0.1)
        time.sleep(4.0)
        qmp.screendump(artifacts_dir / "01-shrine-desktop.png")

        # Exit Lsh to native HolyC prompt, hide AutoComplete sidebar, and start Mfa on COM1
        print("[e2e] exiting Lsh and starting Shrine Mfa on COM1...", flush=True)
        qmp.type_text("exit\n", char_delay=0.08)
        time.sleep(2.0)
        qmp.type_text("AutoComplete(OFF); WinMax;\n", char_delay=0.08)
        time.sleep(1.5)
        qmp.type_text('#include "::/Apps/Mfa";\n', char_delay=0.08)
        time.sleep(2.0)

        mfa = MfaClient("127.0.0.1", mfa_port)
        try:
            mfa.wait_ready(timeout=30.0)
            print("[e2e] Mfa COM1 connected! Creating B:/PutGD and uploading HolyC sources...", flush=True)
            mfa.command('DirMk("B:/PutGD");')
            time.sleep(0.5)
            src_files = [
                "PutGDPng.HC",
                "PutGDCapture.HC",
                "PutGDRedact.HC",
                "PutGDNet.HC",
                "PutGDHistory.HC",
                "PutGD.HC",
            ]
            for name in src_files:
                local_file = src_dir / name
                print(f"[e2e] Mfa put B:/PutGD/{name} ({local_file.stat().st_size} B)", flush=True)
                mfa.put_file(f"B:/PutGD/{name}", local_file)
            print("[e2e] All HolyC files transferred cleanly to B:/PutGD/.", flush=True)
        finally:
            mfa.close()

        # Exit Mfa cleanly back to HolyC prompt
        qmp.send_keys(["esc"])
        time.sleep(1.5)

        # Compile and load PutGD.HC inside Shrine!
        print("[e2e] compiling B:/PutGD/PutGD.HC inside Shrine...", flush=True)
        qmp.type_text('Cd("B:/PutGD");\n', char_delay=0.08)
        time.sleep(1.0)
        qmp.type_text('#include "PutGD.HC";\n', char_delay=0.08)
        time.sleep(4.0)
        qmp.screendump(artifacts_dir / "01c-after-compile.png")

        # Render synthetic sensitive text first so we can capture the pre-redaction baseline via QMP
        print("[e2e] rendering synthetic test window with email + unquoted & quoted secrets...", flush=True)
        qmp.type_text('DocClear; "=== put.gd Shrine Ring-0 E2E Proof ===\\n\\n";\n', char_delay=0.08)
        time.sleep(1.0)
        qmp.type_text('"Synthetic contact : test.user@example.org\\n";\n', char_delay=0.08)
        time.sleep(1.0)
        qmp.type_text('"Synthetic secret  : token=demo_placeholder_9999\\n";\n', char_delay=0.08)
        time.sleep(1.0)
        qmp.type_text('"Synthetic quoted  : password=\'demo_quoted_9999\'\\n";\n', char_delay=0.08)
        time.sleep(1.0)
        qmp.type_text('"Non-sensitive     : Shrine 640x480 16-color VGA\\n\\n";\n', char_delay=0.08)
        time.sleep(2.0)
        before_img = qmp.screendump(artifacts_dir / "02-before-redact.png")

        # Run PutGDCaptureAndUpload(TRUE, "10.0.2.2", 8080, "/upload")!
        print("[e2e] running PutGDCaptureAndUpload over SnailNet...", flush=True)
        qmp.type_text('PutGDCaptureAndUpload(TRUE,"10.0.2.2",8080,"/upload");\n', char_delay=0.08)

        rec = wait_for_upload(relay_url, min_count=1, timeout=90.0)
        print(f"[e2e] received upload from Shrine over SnailNet: {json.dumps(rec)}", flush=True)
        time.sleep(2.0)
        qmp.screendump(artifacts_dir / "02b-after-upload.png")

        uploaded_src = Path(rec["path"])
        uploaded_copy = artifacts_dir / "04-uploaded-redacted.png"
        uploaded_copy.write_bytes(uploaded_src.read_bytes())

        proof = verify_uploaded_png(uploaded_copy, before_img, expected_redacts_min=3, record=rec)
        print(f"[e2e] PNG & redaction verification PASSED: {json.dumps(proof)}", flush=True)

        # Capture screenshot of the native put.gd DolDoc UI!
        print("[e2e] opening put.gd DolDoc UI for screenshot...", flush=True)
        qmp.type_text("PutGD;\n", char_delay=0.08)
        time.sleep(2.5)
        qmp.screendump(artifacts_dir / "02-putgd-ui.png")

        # Dismiss PopUpMenu (Shift+Esc = Abort & Exit / DOCM_CANCEL in TempleOS)
        # and open History.DD for screenshot!
        qmp.send_keys(["shift", "esc"])
        time.sleep(1.5)
        print("[e2e] opening History.DD for screenshot...", flush=True)
        qmp.type_text("PutGDOpenHistory;\n", char_delay=0.08)
        time.sleep(3.0)
        qmp.screendump(artifacts_dir / "03-putgd-history.png")

        summary = {
            "status": "PASS",
            "upload": rec,
            "verification": proof,
            "screenshots": sorted(p.name for p in artifacts_dir.glob("*.png")),
        }
        (artifacts_dir / "e2e_summary.json").write_text(json.dumps(summary, indent=2), encoding="utf-8")
        print(f"[e2e] COMPLETE: {json.dumps(summary)}", flush=True)
        return 0
    except Exception:
        try:
            qmp.screendump(artifacts_dir / "99-on-error.png")
        except Exception:
            pass
        raise
    finally:
        qmp.close()


def main() -> int:
    parser = argparse.ArgumentParser(description="QMP automation driver for Shrine put.gd E2E proof")
    parser.add_argument("--qmp-sock", default=os.environ.get("PUTGD_QMP_SOCK", "/var/tmp/putgd/qmp.sock"))
    parser.add_argument("--relay-url", default="http://127.0.0.1:8080")
    parser.add_argument("--artifacts-dir", default=os.environ.get("PUTGD_ARTIFACTS_DIR", "/var/tmp/putgd/artifacts"))
    parser.add_argument("--src-dir", default=os.environ.get("PUTGD_SRC_DIR", "/opt/putgd/src"))
    parser.add_argument("--mfa-port", type=int, default=7770)
    args = parser.parse_args()
    return run_e2e(args.qmp_sock, args.relay_url, Path(args.artifacts_dir), Path(args.src_dir), args.mfa_port)


if __name__ == "__main__":
    raise SystemExit(main())
