# put.gd for Shrine (HolyC)

A real, Ring-0 [`put.gd`](https://put.gd) screenshot, Quick Redact, DolDoc History, and HTTP upload client written in pure **HolyC** for **[Shrine](https://github.com/minexew/Shrine)** (the networked TempleOS distribution), paired with a stateless **QEMU-in-a-container** runner for Kubernetes and VNC walls.

## Screenshots (captured live from Shrine in QEMU)

| Native DolDoc UI (`PutGD;`) | DolDoc History (`History.DD`) with inline 16-color sprite |
| --- | --- |
| ![put.gd DolDoc UI in Shrine](docs/screenshots/putgd-ui.png) | ![put.gd History.DD in Shrine](docs/screenshots/putgd-history.png) |

### Actual 4-bit indexed PNG encoded in pure HolyC & uploaded over `SnailNet`

Every pixel below was read directly from Ring-0 `gr.dc2`, Quick-Redacted by walking live `CDoc` task buffers, encoded into a standards-compliant 4-bit indexed PNG in pure HolyC (`src/PutGDPng.HC`), and uploaded via HTTP `POST` over Shrine's `SnailNet` TCP/IP stack:

![Uploaded PNG encoded in pure HolyC and redacted in Ring-0](docs/screenshots/uploaded-redacted.png)

## Features

### 1. Pure HolyC Application (`src/`)
- **`src/PutGDCapture.HC`** — Captures the full `640×480` 16-color desktop straight from Ring-0 `gr.dc2` (with live hardware VGA palette via `GrPaletteGet`), plus an interactive mouse-drag region selector (`PutGDCaptureRegionInteractive`).
- **`src/PutGDPng.HC`** — Pure-HolyC 4-bit indexed PNG encoder (`color_type = 3`, `bit_depth = 4`, exact 16-color `PLTE` from `GrPaletteGet`, valid zlib stored-DEFLATE `IDAT` blocks, Adler-32, and IEEE CRC-32). Produces standard PNGs verified directly by Pillow on Linux.
- **`src/PutGDRedact.HC`** — Ring-0 **Quick Redact** that walks every visible Core0 task's live DolDoc (`CDoc`) buffer, detects email addresses and secret tokens (`sk_live_`, `sk_test_`, `ghp_`, `github_pat_`, `AKIA`, `Bearer`, `token=`, `password=`, etc.), maps matches to exact on-screen glyph cells while checking window bounds and `gr.win_z_buf` Z-order occlusion, and blacks them out on the captured `CDC`. Also includes an interactive manual rectangle redactor (`PutGDRedactInteractive`).
- **`src/PutGDNet.HC`** — Uploads PNGs via HTTP/1.0 `POST` over Shrine's `SnailNet` networking stack (supporting both native AMD PCNet and serial `SnailLib`, with segment ACK pacing to work cleanly around Shrine v5.05.1's `Tcp.HC` window byte-order quirk), copies the returned URL straight to TempleOS/Shrine's clipboard (`sys_clip_doc`), and plays a 3-note PC-speaker chirp (`Snd`).
- **`src/PutGDHistory.HC`** — Records every capture into native DolDoc (`~/PutGD/History.DD` on writable hard-drive installs, automatically falling back to `B:/PutGD/History.DD` on live-CD RAM disks) with timestamps, redaction counts, clickable `$BT` Copy URL buttons, and inline 16-color thumbnail sprites (`DC2Sprite` + `DocSprite`).
- **`src/PutGD.HC`** — Native DolDoc main UI (`PutGD;`) with `$BT` buttons (`Capture Screen`, `Capture Region`, `Quick Redact`, `Manual Redact`, `Upload (SnailNet)`, `Copy Last URL`, `Open History`, `Settings`, `Quit`) plus scriptable entrypoints (`PutGDCaptureAndUpload`, `PutGDE2EProof`).

### 2. Companion HTTP-to-HTTPS / S3 / Custom-Uploader Relay (`relay/`)
Shrine's `SnailNet` speaks plain HTTP without TLS. `relay/putgd_relay.py` (Python 3 stdlib only, zero external dependencies) receives `POST /upload` from Shrine, validates the PNG header, stores captures locally (serving them at `/files/<name>.png`), and optionally forwards them over HTTPS to `put.gd`, S3 presigned URLs (`s3-put`), Chibisafe, Zipline, or any custom endpoint:

```sh
# Local receiver mode (default, great for QEMU on 10.0.2.2:8080)
python3 relay/putgd_relay.py --host 0.0.0.0 --port 8080 --output-dir ./uploads

# HTTPS bridge mode (credentials via environment variable only, never CLI flags)
export PUTGD_RELAY_AUTH_VALUE="Bearer <your-token>"
python3 relay/putgd_relay.py \
  --forward-url "https://your-uploader.example/api/upload" \
  --forward-mode zipline \
  --auth-header Authorization
```

Run relay unit tests:
```sh
python3 -m unittest discover -s relay -p 'test_*.py' -v
```

### 3. Stateless QEMU-in-a-Container Runner (`container/`)
- **`container/Containerfile`** — Wraps `qemu-system-x86_64` and pinned **Shrine v5.05.1** ISO (verified against SHA-256 `c64013e89f36095678affa9ef77fb0ad09db622e9f22e50fd46ca4636779dc2c`) using pure TCG emulation (**no `/dev/kvm` required**, runs non-root as UID `1000` on any Kubernetes worker).
- Exposes Shrine's `640×480` 16-color VGA screen on **VNC port `5900`**, HTTP upload receiver on port **`8080`** (reachable from Shrine at `http://10.0.2.2:8080/upload`), QMP control socket at `/var/tmp/putgd/qmp.sock`, and `Mfa` serial COM1 on localhost `7770`.
- Bundles `src/*.HC` both on a secondary ISO (`putgd-src.iso`) and via `http://10.0.2.2:8080/src/`.

Build and run with Podman or Docker:
```sh
podman build -f container/Containerfile -t putgd-holyc:latest .

# Live Shrine with VNC on localhost:5900 and HTTP upload receiver on localhost:8080
podman run --rm -p 5900:5900 -p 8080:8080 putgd-holyc:latest

# Headless automated end-to-end proof (boots Shrine, compiles PutGD.HC, redacts & uploads PNG)
podman run --rm -e PUTGD_MODE=e2e putgd-holyc:latest
```

Run on Kubernetes (override the image with your own registry tag if needed):
```sh
kubectl apply -f container/k8s-live-pod.yaml   # live VNC pod (port 5900)
kubectl apply -f container/k8s-e2e-job.yaml    # automated E2E verification job
```

## Using `put.gd` inside Shrine

1. Boot Shrine (with PCNet networking `-netdev user,id=u1 -device pcnet,netdev=u1`, which auto-configures DHCP on boot).
2. Exit Lambda Shell (`exit`) to the HolyC prompt, copy `src/*.HC` to a writable directory (`~/PutGD` on hard disk or `B:/PutGD` on live CD), and load it:
   ```c
   Cd("B:/PutGD");
   #include "PutGD.HC";
   PutGD;
   ```
3. Or run a one-shot capture + Quick Redact + SnailNet upload from HolyC:
   ```c
   PutGDCaptureAndUpload(TRUE, "10.0.2.2", 8080, "/upload");
   ```

## License

MIT — see [LICENSE](LICENSE).
