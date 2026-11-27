# 08 · End‑to‑end runbook — blank board to a field OTA, as one checklist

> This is the whole thing, in order, as a copy‑pasteable sequence. Every step links to the chapter that
> explains *why*. If you've read [docs/00](00-architecture.md), you can follow this top to bottom and end up
> with a doorbell that recognises faces on the NPU (Neural Processing Unit) and updates itself over the air.
>
> Placeholders: `doorbell-ota.lan` = your update‑server name; `<board>` = the device's LAN address; `main` =
> the Target tag. Nothing here contains a real host, IP, token, or password — fill in your own.

```
 [A] one-time infra      [B] per-board provision     [C] everyday: ship an update
 ─────────────────       ───────────────────────     ───────────────────────────
 build server + runner   flash QLI                    edit model/app → git push
 update-server + keys    enroll + approve             CI builds → stage Target
                         first boot, apps running     create rollout → device pulls (no reboot)
```

---

## Phase A — Stand up the infrastructure (once)

### A1. Build server + CI runner — [docs/03](03-yocto-ci-github-actions.md)

```bash
# on the build box: docker + ~50 GB free, caches on a roomy disk
sudo mkdir -p /srv/yocto/{downloads,sstate} && sudo chown -R "$USER" /srv/yocto
# register the self-hosted runner with the labels the workflows ask for
cd ~/actions-runner
./config.sh --url https://github.com/munoz0raul/doorbell-ota \
  --token <ONE_TIME_TOKEN> --labels self-hosted,yocto,dragonwing,apps --name build-box-01
sudo ./svc.sh install && sudo ./svc.sh start
```

In GitHub → Settings → Actions → **Variables**: set `YOCTO_DL_DIR=/srv/yocto/downloads`,
`YOCTO_SSTATE_DIR=/srv/yocto/sstate`.

### A2. Update‑server + key ceremony — [docs/04](04-update-server-hosting-and-keys.md)

```bash
cd update-server
cp .env.example .env            # set DNSNAME (and/or SERVER_IP)
./devserver-init.sh             # TUF keys + mTLS PKI + admin:admin — RUN ONCE
docker compose up -d            # :8080 web/API, :8443 device gateway
# back up the datadir volume now, and change admin:admin in the UI
```

### A3. Log `fiocli` in (your workstation) — docs/04 Part 4

```bash
fiocli login localdev http://doorbell-ota.lan:8080     # admin:admin
```

---

## Phase B — Provision a board (once per device)

### B1. Build the OS image — [docs/03](03-yocto-ci-github-actions.md)

Either push a change under `kas/**` (CI builds it on the runner), or run it manually: Actions → *yocto-os* →
Run workflow → pick `iq-9075-evk`. Download the `os-iq-9075-evk-<sha>` artifact (contains the
`*.qcomflash.tar.gz`). First build is cold (hours); later builds reuse the caches.

### B2. Flash the board

```bash
# unpack the artifact and flash per the board's QDL/fastboot procedure
tar xzf *.qcomflash.tar.gz
# follow the board flashing steps for your EVK (Evaluation Kit)
```

Attach a USB webcam and an HDMI (High‑Definition Multimedia Interface) display. Boot it; confirm it's on the
LAN and reachable over SSH.

### B3. Enroll the board — [docs/04](04-update-server-hosting-and-keys.md) Part 3

```bash
# ON the board (over SSH). No server host is hard-coded — you pass it.
./scripts/fio-enroll.sh --server http://doorbell-ota.lan:8080 --name front-door --tag main
# approve the printed user code from your workstation:
fiocli --context=localdev devices approve <user-code>
```

The device now holds its mTLS cert and a ready `sota.toml`, and polls the gateway every ~5 s.

### B4. Pre‑stage the per‑board bits the image doesn't carry — [docs/02](02-app-container.md)

The CPU fallback InsightFace models aren't in the image (NPU inference doesn't need them). If you want the CPU
fallback available, drop them into `/root/.insightface` on the board once. Nothing else is needed — the NPU
context binaries are baked into the `doorbell` image for both boards.

---

## Phase C — Ship the first update (and every update after)

This is the loop you'll run forever. Example: you retrained the recognizer.

### C1. Push the change

```bash
git add apps/ && git commit -m "new recognizer model" && git push
```

CI's **apps** lane builds the arm64 images, resolving `dorbell`'s `main` to an exact sha for reproducibility,
and uploads the `apps-<sha>` artifact — [docs/03](03-yocto-ci-github-actions.md) lane A. (A push does **not**
roll anything out; staging is a deliberate step.)

### C2. Stage a signed Target — [docs/05](05-ota-build-and-rollout.md) Part 1

```bash
# the OSTree commit the board already runs (app-only update ⇒ no reboot):
BOOTED=$(ssh <board> "ostree admin status | awk '/\\*/{print \$2}'")

./scripts/stage-app.py \
  --server http://doorbell-ota.lan:8080 --tag main \
  --version "$(date -u +%Y%m%d%H%M%S)" \
  --ostree-hash "$BOOTED" \
  --app doorbell=doorbell-arm64.tar --app doorbell-web=doorbell-web-arm64.tar \
  --compose apps/doorbell/docker-compose.yml \
  --compose apps/doorbell-web/docker-compose.yml \
  --rollout front-door-only --uuids <device-uuid>
```

(`fiocli devices list` gives the UUID. Omit `--rollout` to upload without shipping, then roll out separately.)

### C3. Watch it land

```bash
fiocli --context=localdev updates tail <version> --rollout front-door-only --until-done --timeout 30m
ssh <board> journalctl -fu aktualizr-lite      # "Downloading… Installed…" — no reboot
```

Within a poll interval the board swaps in the new containers. The enrolled roster and detection log survive —
device‑local state is never part of a Target ([docs/00](00-architecture.md), [docs/06](06-device-webserver.md)).

### C4. (Occasionally) an OS update

When you changed a Yocto layer instead, the flow is the same but with the OS half — pass `--ostree-repo` +
`--hardware-id` instead of `--ostree-hash`, and the board reboots once into the new deployment. See
[docs/05](05-ota-build-and-rollout.md) Part 2, and Part 3 for keeping IQ‑9075 and IQ‑8275 Targets apart.

---

## Verify the product works

| Check | How | Expect |
|---|---|---|
| NPU inference, not CPU fallback | `ssh <board> docker logs doorbell 2>&1 \| grep -i htp` | "in‑process HTP engine ready" — **not** `status=0x72` (docs/02) |
| Recognition on screen | stand in front of the camera | green box + name for an enrolled face, red for unknown |
| Self‑enrollment | show a LinkedIn QR to the camera | ~10 frames captured, name appears enrolled |
| Dashboard | browse `http://<board>:8070` from your phone | enrolled people + live detection log w/ thumbnails (docs/06) |
| OTA round trip | run Phase C, bump a visible string | change appears within seconds, no reboot |

## If something's off

- NPU falls back to CPU → [docs/02](02-app-container.md) smoke test + the three‑way version lock.
- Device won't pull → [docs/04](04-update-server-hosting-and-keys.md) troubleshooting (gateway reachability,
  tag match, approval).
- App‑only update tried to reboot → you passed an `--ostree-repo`; use `--ostree-hash` (docs/05).
- CI job stuck *Queued* → no runner advertises the labels (docs/03).

## That's the product

You flashed a board once, mounted it by the door, and now a `git push` reaches it — signed, over the air, in
seconds for an app change. The door relay itself is the one deferred piece ([docs/07](07-door-hardware.md)),
and when you add it, it ships through this very same loop.
