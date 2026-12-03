# 02 · The app as a container

> **Goal:** build two arm64 container images — **`doorbell`** (NPU inference) and **`doorbell-web`**
> (the dashboard) — such that the inference container can reach the HTP NPU from *inside* Docker on a QLI
> board. This is the hardest‑won part of the whole system; the rest of the tutorial just ships what you
> build here.
>
> **Prereqs:** the context binaries from [docs/01](01-ai-pipeline-insightface-aihub-iq9.md) (baked in by the
> build). You can build the images anywhere with `docker buildx` + arm64 emulation; they only *run* on a board.

## Why go to all this trouble? (read this even if you skip the rest)

In a demo you just run the Python script on the board. In a product you want to fix a bug or ship a better
model *without* rebuilding the whole operating system and re‑flashing every device — an hours‑long process
that forces a reboot. Packaging the app as a **container** lets it update on its own in seconds, the way an app
updates on your phone while the phone's OS stays put. That single decision is what makes "a retrained model is
just an app update" true.

The cost of that convenience is this chapter: making the AI chip reachable from *inside* a container on
Qualcomm hardware is genuinely finicky, and when it's wrong nothing crashes — inference just silently runs
~20× slower on the CPU (Central Processing Unit). Every rule below exists to prevent that silent fallback.

**First read:** the section just below and the smoke test at the very end are enough to understand the shape.
The decision‑by‑decision middle is reference for when the NPU (Neural Processing Unit) won't come up — dive in
then.

## Why the app is a container (not baked into the OS)

If the app lived in the Yocto rootfs, every Python change — a tweaked threshold, a retrained model — would
mean a full OS rebuild and an OS update (reboot) on every device. As a container it updates in its own OTA
lane: pull a new image, restart the container, **no reboot**, seconds to the field. That single decision is
what makes "a retrained model is an app update" true.

The cost of that decision is this document: reaching Qualcomm's NPU from inside a container takes specific
host plumbing. Get it wrong and nothing *crashes* — the HTP session is silently refused and inference falls
back to CPU at ~20× the latency. Every rule below exists to avoid that silent fallback.

## The two images at a glance

| | `doorbell` | `doorbell-web` |
|---|---|---|
| Base | `ubuntu:24.04` | `python:3.12-slim` |
| Size | large (QNN runtime, OpenCV, models) | tiny (Flask only) |
| Network | `network_mode: host` | one port, `8070:8070` |
| Privilege | `privileged: true` + device nodes | none |
| NPU? | yes — this is the whole point | no (reads SQLite only) |
| Covered in | this doc | [docs/06](06-device-webserver.md) |

They share exactly one thing: the host directory `/var/doorbell`, written by `doorbell`, read `:ro` by
`doorbell-web`. Keep them decoupled — a CSS tweak must never force a rebuild of the inference image.

## The `doorbell` image, decision by decision

The full file is [`apps/doorbell/Dockerfile`](../apps/doorbell/Dockerfile). The choices that matter:

### Base = `ubuntu:24.04`, and *only* 24.04

The board forwards its FastRPC userspace library (`libcdsprpc.so`) into the container. That library links
**GLIBC (GNU C Library) 2.38+**. `ubuntu:24.04` ships GLIBC 2.39 ✅. `ubuntu:22.04` ships 2.35 ❌ — FastRPC
fails with `err 4000`, HTP never opens, silent CPU fallback. This is non‑negotiable.

### Python 3.10 via deadsnakes, in a venv

`qai-appbuilder` (the in‑process QNN runtime) only ships a **`cp310`** wheel. Ubuntu 24.04's system Python is
3.12. So we add the deadsnakes PPA (Personal Package Archive), install `python3.10`, and build a venv at
`/opt/venv` that becomes the container's `python3`. The system 3.12 is left untouched.

### `qai-appbuilder` pinned to match the board's QAIRT

```dockerfile
ARG QAI_APPBUILDER_WHEEL=https://github.com/qualcomm/qai-appbuilder/releases/download/v2.50.0/qai_appbuilder-2.50.0-cp310-cp310-linux_aarch64.whl
RUN pip install --no-cache-dir "$QAI_APPBUILDER_WHEEL"
```

This wheel bundles the QNN runtime libs and the HTP skels, so no separate QAIRT SDK install is needed. **It
must match the board DSP firmware's QAIRT version** (2.50 here) and the version the `.bin` files were built
at in [docs/01](01-ai-pipeline-insightface-aihub-iq9.md). PyPI no longer ships 2.50.x — the only public
cp310 build is this GitHub release. If your board runs different firmware (say 2.51), override the build arg
with the matching wheel and rebuild the `.bin` files to match. All three — firmware, wheel, `.bin` — move
together.

### The app source is *cloned*, not vendored

```dockerfile
ARG DORBELL_REPO=https://github.com/munoz0raul/dorbell
ARG DORBELL_REF=main
RUN git clone "$DORBELL_REPO" /tmp/dorbell && git -C /tmp/dorbell checkout "$DORBELL_REF" && \
    pip install --no-cache-dir -r /tmp/dorbell/container/requirements.txt
RUN cp /tmp/dorbell/doorbell.py /app/ && cp -r /tmp/dorbell/qnn_context /app/
```

The doorbell app lives in its own public repo; this repo stays thin and always tracks the demo.
**`release-app.sh` resolves `main` to an exact commit SHA and passes it as `DORBELL_REF`** (there is no CI —
the release script does this), so a given Target is byte‑for‑byte reproducible (see
[docs/03](03-build-and-release.md)). The IQ‑9075 (v73/`qcs9075`) context binaries (`qnn_context/`) are
copied in — ~5 MB — and `start.sh` pins the app to that pair at runtime.

### The three files this repo adds — and the build‑time wiring

```dockerfile
COPY doorbell_sink.py /app/doorbell_sink.py   # dashboard state sink (docs/06)
COPY door.py          /app/door.py            # physical door‑relay seam, disabled by default (docs/07)
COPY wire_hooks.py    /app/wire_hooks.py      # idempotent build‑time patcher
RUN  python3 /app/wire_hooks.py /app/doorbell.py
```

The upstream app is cloned verbatim and knows nothing about this repo's dashboard or door seam. Rather than
**fork** it, `wire_hooks.py` applies three tiny, additive hooks to the cloned `doorbell.py` **at build time**:
an `import`, a `record_enroll()` at the QR‑enrollment point, and a `record_detection()` + `door.actuate()` at
the access‑decision point. The patcher is anchored (each insertion matches an exact upstream line) and
idempotent — if upstream drifts and an anchor is missing, **the build fails loudly here** instead of shipping a
silently‑unwired app. Both `doorbell_sink.py` and `door.py` are import‑safe no‑ops until called, so the wiring
never changes inference behaviour. The hooks are detailed in [docs/06](06-device-webserver.md) (sink) and
[docs/07](07-door-hardware.md) (door). Because this happens in the image, you never hand‑edit the upstream app.

### What is **not** baked in

The InsightFace CPU ONNX models (`buffalo_sc`) are left out — large, and only needed for the CPU fallback.
Pre‑stage them once and mount read‑only; absent is fine, because the NPU path doesn't read them.

## `start.sh`: the four things static compose can't do

The container runs [`apps/doorbell/start.sh`](../apps/doorbell/start.sh) as root, does privileged setup, then
drops to a non‑root UID. Four jobs:

1. **Find the board's FastRPC *shell* and symlink its directory to `/usr/lib/dsp/cdsp`.** The in‑container
   FastRPC library can't read the board's device‑tree model, so it falls back to probing that hardcoded path
   for the shell `fastrpc_shell_unsigned_3`. The board keeps it under `/usr/share/qcom/.../dsp/cdsp`; the
   script `find`s that dir and symlinks it. Needs root. **Key on the shell alone** — the QNN HTP *skel*
   (`libQnnHtpV73Skel.so`) is **not** on the board, it ships inside the `qai-appbuilder` wheel, and the wheel
   also sets `ADSP_LIBRARY_PATH` to its own libs. (This is the fix for a real freeze: an earlier `start.sh`
   additionally required the skel to be present on the board next to the shell, found none, and so never
   created the symlink → the HTP session was refused and, under camera load, the execute path spun on a dead
   DSP session holding the Python GIL → the UI froze. See the `start.sh` header.)
2. **Never set `ADSP_LIBRARY_PATH` by hand, and pin `DOORBELL_SOC_TAG=qcs9075`** so the app loads the IQ‑9075
   (HTP v73) context binary. The wheel's own `ADSP_LIBRARY_PATH` must win — override it and FastRPC can't find
   the skel (`Failed to load skel`, `qnn_open 0x80000406`), another silent CPU fallback. If no board shell is
   found at all, `start.sh` says so plainly and starts on CPU rather than pretending (see
   [docs/01](01-ai-pipeline-insightface-aihub-iq9.md) for the version triad).
3. **Prepare `/var/doorbell`** (world‑writable `thumbs/`) so the dropped UID can write the SQLite + thumbnails
   the dashboard reads.
4. **Drop to the Weston UID via `gosu`** so Weston's UID‑based XWayland auth lets the OpenCV window draw on
   the physical HDMI (High‑Definition Multimedia Interface) screen. If there's no Weston socket, fall back to
   Xvfb (inference still runs; the view just appears nowhere).

> **The non‑root device‑access subtlety.** Dropping from root loses blanket device access, but the HTP
> session must open `/dev/fastrpc-cdsp` and `/dev/dma_heap/system`, and the camera opens `/dev/video*`. In a
> privileged container these nodes carry their **host** GIDs (Group IDs). So `start.sh` reads each node's gid
> and adds the target user to a matching group before the `gosu` drop. Skip this and you're root‑only or
> device‑denied — either way, no NPU.

## The compose file: why it's `privileged` + host‑net

[`apps/doorbell/docker-compose.yml`](../apps/doorbell/docker-compose.yml):

```yaml
services:
  doorbell:
    image: demo-server.local/doorbell:latest   # sentinel; the Target pins the real digest
    network_mode: host
    privileged: true
    environment:
      DOORBELL_STATE_DIR: /var/doorbell
    volumes:
      - /var/doorbell:/var/doorbell                                   # shared product state
      - /usr/share/qcom:/usr/share/qcom:ro                            # DSP shell only (skel ships in the wheel)
      - /usr/lib/libcdsprpc.so:/usr/lib/aarch64-linux-gnu/libcdsprpc.so:ro   # (+ .so.1, .so.1.0.0)
      - /usr/lib/libadsprpc.so:/usr/lib/aarch64-linux-gnu/libadsprpc.so:ro   # (+ .so.1, .so.1.0.0)
      - /root/.insightface:/app/.insightface:ro                       # CPU fallback models (optional)
      - /tmp/.X11-unix:/tmp/.X11-unix                                 # Weston XWayland socket
```

Why these:

- **`privileged`** — `start.sh` symlinks a system path and needs every device node without enumerating
  `--device` flags. A locked‑down alternative (explicit CDI/`--device` + capabilities) is possible, but
  `privileged` is what the proven demo uses, so that's what ships here.
- **host networking** — parity with the rest of the demo apps. The inference app itself binds no port (its UI
  is the on‑screen window); the dashboard is the separate `doorbell-web` app.
- **the six lib bind‑mounts** — QLI keeps these libs in a **flat** `/usr/lib`; the ubuntu:24.04 container
  looks for them under the **multiarch** `/usr/lib/aarch64-linux-gnu/`. The mounts bridge the two layouts.
  (QLI ships no `libdmabufheap`; `qai-appbuilder` doesn't need it.)

## Build the images (arm64)

On any machine with `docker buildx` and arm64 support:

```bash
# one-time: an arm64-capable builder
docker buildx create --name arm64 --use 2>/dev/null || docker buildx use arm64

# doorbell — pass the pinned app SHA for reproducibility
docker buildx build --platform linux/arm64 \
  --build-arg DORBELL_REF=<commit-sha> \
  -t demo-server.local/doorbell:latest \
  --output type=oci,dest=images/doorbell.oci.tar \
  apps/doorbell

# doorbell-web
docker buildx build --platform linux/arm64 \
  -t demo-server.local/doorbell-web:latest \
  --output type=oci,dest=images/doorbell-web.oci.tar \
  apps/doorbell-web
```

The OCI (Open Container Initiative) tarballs are the image format OTA Targets are built from in
[docs/05](05-ota-build-and-rollout.md). You don't normally run this by hand — `scripts/release-app.sh`
does the arm64 `buildx` + bundle for you ([docs/03](03-build-and-release.md)); the commands above are the
underlying steps, useful for a local smoke test.

## Verify on a board (before involving OTA)

Copy both OCI tarballs to a board, load, and run with compose to confirm the NPU path works *before* you
wire up updates:

```bash
docker load -i doorbell.oci.tar
docker load -i doorbell-web.oci.tar
docker compose -f apps/doorbell/docker-compose.yml up -d
docker compose -f apps/doorbell-web/docker-compose.yml up -d

# the smoke test that matters — did it reach the HTP, or fall back to CPU?
docker logs $(docker ps -q -f name=doorbell) 2>&1 | grep -E "NPU|HTP|DSP|CPU"
# want: "[NPU] in-process HTP engine ready" and "SoC=qcs9075"
# bad:  "status=0x72" / "falls back to CPU"  → version mismatch; recheck the wheel/.bin/firmware triad
```

If you see the fallback, the three‑way version lock (firmware ⟷ `qai-appbuilder` wheel ⟷ `.bin`) is broken —
that's the first thing to check, every time.

## Next

- Get the OS these containers run on built & released from your box → [docs/03 · Build & release](03-build-and-release.md)
- Ship these images over the air → [docs/05 · Building & rolling out OTA updates](05-ota-build-and-rollout.md)
- The dashboard image in detail → [docs/06 · On‑device web dashboard](06-device-webserver.md)
