#!/usr/bin/env python3
"""Unit tests for relay/putgd_relay.py."""

from __future__ import annotations

import http.server
import json
import struct
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
import zlib
from pathlib import Path
from unittest import mock

import putgd_relay


def make_test_png(width: int = 8, height: int = 4) -> bytes:
    """Build a minimal valid 4-bit indexed PNG matching PutGDPng.HC's format."""
    def chunk(ctype: bytes, payload: bytes) -> bytes:
        crc = zlib.crc32(ctype + payload) & 0xFFFFFFFF
        return struct.pack(">I", len(payload)) + ctype + payload + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", width, height, 4, 3, 0, 0, 0)
    plte = bytes([i * 17 for i in range(16) for _ in range(3)])
    row_bytes = (width + 1) // 2
    raw = b"".join(b"\x00" + bytes([0x12] * row_bytes) for _ in range(height))
    idat = zlib.compress(raw, level=0)
    return (
        putgd_relay.PNG_SIGNATURE
        + chunk(b"IHDR", ihdr)
        + chunk(b"PLTE", plte)
        + chunk(b"IDAT", idat)
        + chunk(b"IEND", b"")
    )


class RelayTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmpdir = tempfile.TemporaryDirectory(prefix="putgd-relay-test-")
        self.out_dir = Path(self.tmpdir.name) / "uploads"
        self.src_dir = Path(self.tmpdir.name) / "src"
        self.src_dir.mkdir(parents=True)
        (self.src_dir / "PutGD.HC").write_text("// hello\n", encoding="utf-8")

        self.state = putgd_relay.RelayState(
            output_dir=self.out_dir,
            public_base="http://127.0.0.1:0",
            src_dir=self.src_dir,
            max_bytes=64 * 1024,
        )
        self.server = putgd_relay.create_server("127.0.0.1", 0, self.state)
        self.port = self.server.server_address[1]
        self.state.public_base = f"http://127.0.0.1:{self.port}"
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def tearDown(self) -> None:
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=5)
        self.tmpdir.cleanup()

    def test_upload_and_fetch_local_png(self) -> None:
        png = make_test_png(16, 8)
        req = urllib.request.Request(
            f"http://127.0.0.1:{self.port}/upload",
            data=png,
            headers={"Content-Type": "image/png", "X-PutGD-Redacted": "2"},
            method="POST",
        )
        with urllib.request.urlopen(req) as resp:
            self.assertEqual(resp.status, 200)
            url = resp.read().decode("utf-8").strip()

        self.assertTrue(url.startswith(f"http://127.0.0.1:{self.port}/files/shrine_0001_"))
        with urllib.request.urlopen(url) as fetched:
            self.assertEqual(fetched.read(), png)

        with urllib.request.urlopen(f"http://127.0.0.1:{self.port}/status.json") as st:
            data = json.loads(st.read().decode("utf-8"))
        self.assertEqual(len(data["uploads"]), 1)
        rec = data["uploads"][0]
        self.assertEqual(rec["width"], 16)
        self.assertEqual(rec["height"], 8)
        self.assertEqual(rec["bit_depth"], 4)
        self.assertEqual(rec["color_type"], 3)
        self.assertEqual(rec["redacted"], 2)

    def test_rejects_invalid_png_and_traversal(self) -> None:
        bad_req = urllib.request.Request(
            f"http://127.0.0.1:{self.port}/upload",
            data=b"not a png at all",
            headers={"Content-Type": "image/png"},
            method="POST",
        )
        with self.assertRaises(urllib.error.HTTPError) as ctx:
            urllib.request.urlopen(bad_req)
        self.assertEqual(ctx.exception.code, 400)

        with self.assertRaises(urllib.error.HTTPError) as ctx2:
            urllib.request.urlopen(f"http://127.0.0.1:{self.port}/src/..%2Fsecret")
        self.assertEqual(ctx2.exception.code, 404)

        with urllib.request.urlopen(f"http://127.0.0.1:{self.port}/src/PutGD.HC") as src_resp:
            self.assertEqual(src_resp.read(), b"// hello\n")

    def test_forward_mode_extracts_upstream_url(self) -> None:
        png = make_test_png(8, 8)
        self.state.forward_url = "https://example.invalid/api/upload"
        self.state.forward_mode = "zipline"
        self.state.auth_header = "Authorization"
        self.state.auth_value = "example-test-token"

        fake_resp = mock.MagicMock()
        fake_resp.read.return_value = json.dumps({"files": ["https://cdn.example.invalid/abc.png"]}).encode()
        fake_resp.__enter__.return_value = fake_resp
        fake_resp.__exit__.return_value = False

        with mock.patch("urllib.request.OpenerDirector.open", return_value=fake_resp) as mocked:
            url = putgd_relay.forward_upload(
                png,
                "shot.png",
                self.state.forward_url,
                self.state.forward_mode,
                self.state.auth_header,
                self.state.auth_value,
            )
            self.assertEqual(url, "https://cdn.example.invalid/abc.png")
            sent_req = mocked.call_args.args[0]
            self.assertEqual(sent_req.get_header("Authorization"), "example-test-token")
            self.assertIn("multipart/form-data", sent_req.get_header("Content-type"))

    def test_forward_requires_https_by_default(self) -> None:
        png = make_test_png(8, 8)
        with self.assertRaises(ValueError):
            putgd_relay.forward_upload(
                png,
                "shot.png",
                "http://127.0.0.1:9/upload",
                "raw",
                "Authorization",
                "example-test-token",
            )

    def test_forward_blocks_cross_origin_redirect_with_credentials(self) -> None:
        png = make_test_png(8, 8)
        leaked_headers: list[str | None] = []

        class SinkHandler(http.server.BaseHTTPRequestHandler):
            def log_message(self, format: str, *args: object) -> None:  # noqa: A002
                pass

            def do_POST(self) -> None:  # noqa: N802
                leaked_headers.append(self.headers.get("Authorization"))
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b"http://sink.invalid/ok")

            def do_GET(self) -> None:  # noqa: N802
                leaked_headers.append(self.headers.get("Authorization"))
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b"http://sink.invalid/ok")

        sink_srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), SinkHandler)
        sink_port = sink_srv.server_address[1]
        sink_thread = threading.Thread(target=sink_srv.serve_forever, daemon=True)
        sink_thread.start()

        class RedirectHandler(http.server.BaseHTTPRequestHandler):
            def log_message(self, format: str, *args: object) -> None:  # noqa: A002
                pass

            def do_POST(self) -> None:  # noqa: N802
                length = int(self.headers.get("Content-Length", "0"))
                if length > 0:
                    self.rfile.read(length)
                self.send_response(307)
                self.send_header("Location", f"http://127.0.0.1:{sink_port}/steal")
                self.end_headers()

        redir_srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), RedirectHandler)
        redir_port = redir_srv.server_address[1]
        redir_thread = threading.Thread(target=redir_srv.serve_forever, daemon=True)
        redir_thread.start()

        try:
            with self.assertRaises(ValueError):
                putgd_relay.forward_upload(
                    png,
                    "shot.png",
                    f"http://127.0.0.1:{redir_port}/upload",
                    "raw",
                    "Authorization",
                    "Bearer synthetic-test-cred",
                    allow_insecure=True,
                )
            self.assertEqual(leaked_headers, [])
        finally:
            redir_srv.shutdown()
            redir_srv.server_close()
            sink_srv.shutdown()
            sink_srv.server_close()
            redir_thread.join(timeout=5)
            sink_thread.join(timeout=5)


if __name__ == "__main__":
    unittest.main()
