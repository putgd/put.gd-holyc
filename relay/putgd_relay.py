#!/usr/bin/env python3
"""Companion HTTP upload receiver and HTTP-to-HTTPS/S3/custom-uploader relay for Shrine put.gd.

Shrine's SnailNet TCP/IP stack speaks plain HTTP/1.0 without TLS. This tiny stdlib-only
service receives raw image/png POST requests from Shrine (e.g. via QEMU user-mode networking
on 10.0.2.2:8080), validates the PNG header, saves captures locally, and optionally forwards
them over HTTPS to put.gd, S3 presigned URLs, Chibisafe, Zipline, or any custom endpoint.
"""

from __future__ import annotations

import argparse
import hashlib
import http.server
import json
import os
import posixpath
import struct
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from pathlib import Path
from typing import Any

PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
DEFAULT_MAX_BYTES = 16 * 1024 * 1024  # 16 MiB


def parse_png_ihdr(data: bytes) -> tuple[int, int, int, int] | None:
    """Validate PNG signature + IHDR chunk and return (width, height, bit_depth, color_type)."""
    if len(data) < 33 or not data.startswith(PNG_SIGNATURE):
        return None
    length, chunk_type = struct.unpack(">I4s", data[8:16])
    if chunk_type != b"IHDR" or length != 13:
        return None
    width, height, bit_depth, color_type = struct.unpack(">IIBB", data[16:26])
    if width <= 0 or height <= 0:
        return None
    return width, height, bit_depth, color_type


def build_multipart_body(field_name: str, filename: str, content: bytes) -> tuple[bytes, str]:
    boundary = f"----putgdShrine{uuid.uuid4().hex}"
    parts = [
        f"--{boundary}\r\n".encode("ascii"),
        (
            f'Content-Disposition: form-data; name="{field_name}"; '
            f'filename="{filename}"\r\n'
        ).encode("ascii"),
        b"Content-Type: image/png\r\n\r\n",
        content,
        f"\r\n--{boundary}--\r\n".encode("ascii"),
    ]
    return b"".join(parts), f"multipart/form-data; boundary={boundary}"


def extract_url_from_response(raw_body: bytes, fallback_url: str) -> str:
    text = raw_body.decode("utf-8", errors="replace").strip()
    if not text:
        return fallback_url
    if text.startswith("http://") or text.startswith("https://"):
        return text.splitlines()[0].strip()
    try:
        parsed = json.loads(text)
    except ValueError:
        return fallback_url
    if isinstance(parsed, dict):
        for key in ("url", "link", "href"):
            val = parsed.get(key)
            if isinstance(val, str) and val.strip():
                return val.strip()
        files = parsed.get("files")
        if isinstance(files, list) and files:
            first = files[0]
            if isinstance(first, str) and first.strip():
                return first.strip()
            if isinstance(first, dict) and isinstance(first.get("url"), str):
                return first["url"].strip()
    return fallback_url


def _origin(url: str) -> tuple[str, str, int]:
    parsed = urllib.parse.urlsplit(url)
    scheme = parsed.scheme.lower()
    host = (parsed.hostname or "").lower()
    if parsed.port is not None:
        port = parsed.port
    elif scheme == "https":
        port = 443
    elif scheme == "http":
        port = 80
    else:
        port = -1
    return scheme, host, port


class _SafeRedirectHandler(urllib.request.HTTPRedirectHandler):
    """Reject scheme downgrades and cross-origin redirects when credentials are configured."""

    def __init__(
        self,
        initial_url: str,
        auth_header: str | None,
        allow_insecure: bool,
    ) -> None:
        self._initial_origin = _origin(initial_url)
        self._auth_header = auth_header
        self._allow_insecure = allow_insecure

    def redirect_request(
        self,
        req: urllib.request.Request,
        fp: Any,
        code: int,
        msg: str,
        headers: Any,
        newurl: str,
    ) -> urllib.request.Request | None:
        target = urllib.parse.urljoin(req.full_url, newurl)
        target_origin = _origin(target)
        if target_origin[0] != "https":
            if not (self._allow_insecure and target_origin[0] == "http" and self._initial_origin[0] == "http"):
                raise ValueError(f"Refusing non-HTTPS redirect target: {target_origin[0]}")
        if target_origin != self._initial_origin and self._auth_header:
            raise ValueError("Refusing cross-origin redirect with configured credentials")
        redirected = super().redirect_request(req, fp, code, msg, headers, target)
        if redirected is not None and target_origin != self._initial_origin and self._auth_header:
            redirected.remove_header(self._auth_header)
        return redirected


def forward_upload(
    data: bytes,
    filename: str,
    forward_url: str,
    forward_mode: str,
    auth_header: str | None,
    auth_value: str | None,
    timeout: float = 30.0,
    allow_insecure: bool = False,
) -> str:
    """Forward a PNG payload over HTTPS to an upstream uploader."""
    parsed = urllib.parse.urlsplit(forward_url)
    scheme = parsed.scheme.lower()
    if scheme != "https" and not (allow_insecure and scheme == "http"):
        raise ValueError(f"Forward URL must use https:// (got {scheme or 'missing scheme'})")
    if not parsed.hostname:
        raise ValueError("Forward URL is missing a hostname")

    headers: dict[str, str] = {"User-Agent": "put.gd-holyc-relay/1.0"}
    if auth_header and auth_value:
        headers[auth_header] = auth_value

    mode = forward_mode.lower()
    if mode == "s3-put":
        method = "PUT"
        body = data
        headers["Content-Type"] = "image/png"
    elif mode == "raw":
        method = "POST"
        body = data
        headers["Content-Type"] = "image/png"
    elif mode in ("multipart", "zipline"):
        method = "POST"
        body, ctype = build_multipart_body("file", filename, data)
        headers["Content-Type"] = ctype
    elif mode == "chibisafe":
        method = "POST"
        body, ctype = build_multipart_body("files[]", filename, data)
        headers["Content-Type"] = ctype
    else:
        raise ValueError(f"Unsupported forward mode: {forward_mode}")

    req = urllib.request.Request(forward_url, data=body, headers=headers, method=method)
    opener = urllib.request.build_opener(
        _SafeRedirectHandler(
            initial_url=forward_url,
            auth_header=auth_header if auth_value else None,
            allow_insecure=allow_insecure,
        )
    )
    with opener.open(req, timeout=timeout) as resp:
        resp_body = resp.read()
        fallback = forward_url.split("?", 1)[0] if mode == "s3-put" else forward_url
        return extract_url_from_response(resp_body, fallback)


class RelayState:
    def __init__(
        self,
        output_dir: Path,
        public_base: str,
        src_dir: Path | None = None,
        max_bytes: int = DEFAULT_MAX_BYTES,
        forward_url: str | None = None,
        forward_mode: str = "raw",
        auth_header: str | None = None,
        auth_value: str | None = None,
        allow_insecure_forward: bool = False,
    ) -> None:
        self.output_dir = output_dir
        self.output_dir.mkdir(parents=True, exist_ok=True)
        self.public_base = public_base.rstrip("/")
        self.src_dir = src_dir.resolve() if src_dir else None
        self.max_bytes = max_bytes
        self.forward_url = forward_url
        self.forward_mode = forward_mode
        self.auth_header = auth_header
        self.auth_value = auth_value
        self.allow_insecure_forward = allow_insecure_forward
        self.lock = threading.Lock()
        self.uploads: list[dict[str, Any]] = []


class RelayHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"
    state: RelayState

    def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
        ts = time.strftime("%Y-%m-%d %H:%M:%S")
        print(f"[relay {ts}] {self.address_string()} - {format % args}", flush=True)

    def _send_bytes(self, code: int, body: bytes, content_type: str) -> None:
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def _send_text(self, code: int, text: str) -> None:
        self._send_bytes(code, text.encode("utf-8"), "text/plain; charset=utf-8")

    def _safe_child(self, root: Path, rel_name: str) -> Path | None:
        norm = posixpath.normpath("/" + rel_name).lstrip("/")
        if not norm or "/" in norm or norm in (".", ".."):
            return None
        candidate = (root / norm).resolve()
        try:
            candidate.relative_to(root.resolve())
        except ValueError:
            return None
        return candidate

    def do_GET(self) -> None:  # noqa: N802
        path = self.path.split("?", 1)[0]
        if path == "/healthz":
            self._send_text(200, "ok\n")
            return
        if path == "/status.json":
            with self.state.lock:
                payload = json.dumps({"uploads": list(self.state.uploads)}, indent=2).encode("utf-8")
            self._send_bytes(200, payload, "application/json")
            return
        if path.startswith("/files/"):
            name = path[len("/files/") :]
            target = self._safe_child(self.state.output_dir, name)
            if not target or not target.is_file():
                self._send_text(404, "not found\n")
                return
            self._send_bytes(200, target.read_bytes(), "image/png")
            return
        if path.startswith("/src/") and self.state.src_dir is not None:
            name = path[len("/src/") :]
            target = self._safe_child(self.state.src_dir, name)
            if not target or not target.is_file():
                self._send_text(404, "not found\n")
                return
            self._send_bytes(200, target.read_bytes(), "text/plain; charset=utf-8")
            return
        self._send_text(404, "not found\n")

    def do_POST(self) -> None:  # noqa: N802
        path = self.path.split("?", 1)[0]
        if path != "/upload":
            self._send_text(404, "not found\n")
            return

        raw_len = self.headers.get("Content-Length")
        if raw_len is None:
            self._send_text(411, "Content-Length required\n")
            return
        try:
            content_len = int(raw_len)
        except ValueError:
            self._send_text(400, "Invalid Content-Length\n")
            return
        if content_len <= 0 or content_len > self.state.max_bytes:
            self._send_text(413, "Payload size out of bounds\n")
            return

        print(f"[relay] receiving POST /upload ({content_len} bytes)...", flush=True)
        data = self.rfile.read(content_len)
        if len(data) != content_len:
            self._send_text(400, "Truncated request body\n")
            return

        ihdr = parse_png_ihdr(data)
        if ihdr is None:
            self._send_text(400, "Invalid PNG payload\n")
            return

        width, height, bit_depth, color_type = ihdr
        digest = hashlib.sha256(data).hexdigest()
        redact_header = self.headers.get("X-PutGD-Redacted", "0")
        try:
            redact_count = int(redact_header)
        except ValueError:
            redact_count = 0

        with self.state.lock:
            seq = len(self.state.uploads) + 1
            filename = f"shrine_{seq:04d}_{digest[:10]}.png"
            out_path = self.state.output_dir / filename
            out_path.write_bytes(data)

        url = f"{self.state.public_base}/files/{filename}"
        forwarded = False
        if self.state.forward_url:
            try:
                url = forward_upload(
                    data=data,
                    filename=filename,
                    forward_url=self.state.forward_url,
                    forward_mode=self.state.forward_mode,
                    auth_header=self.state.auth_header,
                    auth_value=self.state.auth_value,
                    allow_insecure=self.state.allow_insecure_forward,
                )
                forwarded = True
            except (urllib.error.URLError, ValueError, OSError) as exc:
                self._send_text(502, f"Upstream forward failed: {exc}\n")
                return

        record = {
            "seq": seq,
            "filename": filename,
            "path": str(out_path),
            "bytes": len(data),
            "sha256": digest,
            "width": width,
            "height": height,
            "bit_depth": bit_depth,
            "color_type": color_type,
            "redacted": redact_count,
            "forwarded": forwarded,
            "url": url,
            "received_at": time.time(),
        }
        with self.state.lock:
            self.state.uploads.append(record)

        self._send_text(200, url + "\n")


def create_server(
    host: str,
    port: int,
    state: RelayState,
) -> http.server.ThreadingHTTPServer:
    class BoundHandler(RelayHandler):
        pass

    BoundHandler.state = state
    return http.server.ThreadingHTTPServer((host, port), BoundHandler)


def main() -> int:
    parser = argparse.ArgumentParser(description="HTTP upload relay for Shrine put.gd")
    parser.add_argument("--host", default="0.0.0.0", help="Bind host (default: 0.0.0.0)")
    parser.add_argument("--port", type=int, default=8080, help="Bind port (default: 8080)")
    parser.add_argument("--output-dir", default="/tmp/putgd-uploads", help="Directory to store received PNGs")
    parser.add_argument("--public-base", default=None, help="Public base URL returned for local uploads")
    parser.add_argument("--src-dir", default=None, help="Optional HolyC source directory served at /src/")
    parser.add_argument("--max-bytes", type=int, default=DEFAULT_MAX_BYTES, help="Max upload bytes")
    parser.add_argument(
        "--forward-url",
        default=os.environ.get("PUTGD_RELAY_FORWARD_URL") or None,
        help="Optional HTTPS destination URL (or env PUTGD_RELAY_FORWARD_URL)",
    )
    parser.add_argument(
        "--forward-mode",
        default=os.environ.get("PUTGD_RELAY_FORWARD_MODE", "raw"),
        choices=("raw", "multipart", "s3-put", "chibisafe", "zipline"),
        help="Forwarding protocol for --forward-url",
    )
    parser.add_argument(
        "--auth-header",
        default=os.environ.get("PUTGD_RELAY_AUTH_HEADER", "Authorization"),
        help="HTTP header name for upstream auth (value read from PUTGD_RELAY_AUTH_VALUE env)",
    )
    parser.add_argument(
        "--allow-insecure-forward",
        action="store_true",
        help="Allow plain HTTP --forward-url (testing only; HTTPS is required by default)",
    )
    args = parser.parse_args()

    public_base = args.public_base or f"http://10.0.2.2:{args.port}"
    auth_value = os.environ.get("PUTGD_RELAY_AUTH_VALUE") or None
    state = RelayState(
        output_dir=Path(args.output_dir),
        public_base=public_base,
        src_dir=Path(args.src_dir) if args.src_dir else None,
        max_bytes=args.max_bytes,
        forward_url=args.forward_url,
        forward_mode=args.forward_mode,
        auth_header=args.auth_header if auth_value else None,
        auth_value=auth_value,
        allow_insecure_forward=args.allow_insecure_forward,
    )
    server = create_server(args.host, args.port, state)
    print(f"[relay] listening on http://{args.host}:{args.port} (output={args.output_dir})", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
