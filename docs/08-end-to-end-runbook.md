# 08 · End‑to‑end runbook — blank board to a field OTA, as one checklist

> This is the whole thing, in order, as a copy‑pasteable sequence. Every step links to the chapter that
> explains *why*. If you've read [docs/00](00-architecture.md), you can follow this top to bottom and end up
> with a doorbell that recognises faces on the NPU (Neural Processing Unit) and updates itself over the air.
>
> Placeholders: `<board>` = the device's LAN address; `main` = the Target tag; `front-door` = a rollout
> group. Nothing here contains a real host, IP, token, or password — fill in your own. Everything in Phases A
> and C runs **on the build/release box**; the server is reached over `localhost`, so no host/IP is ever
> typed.

> **First time through? Don't let the length scare you.** The whole thing is three phases, and you only ever
> repeat the last one: **(A)** stand up one server — *once*; **(B)** flash and register each device — *once per
> device*; **(C)** ship updates — *forever, one command at a time*. Most of the words below are one‑time setup
> you'll rarely revisit; the part you actually live in day to day (Phase C) is short.

```
 [A] one-time infra          [B] per-device provision    [C] everyday: ship an update
 ─────────────────           ───────────────────────     ───────────────────────────
 one box: docker + caches    build + flash the OS         edit model/app → git push
 fioserver + key ceremony    self-enroll on first boot    git pull → run a release script
 fiocli login + site.yml     first boot, apps running     --rollout → device pulls (no reboot)
```

The model, in one line: **`git push` is source control; a release is a deliberate script you run on the
box** ([docs/03](03-build-and-release.md)). There is no CI and no runner.

---

## Phase A — Stand up the one box (once)

### A1. Build/release box prerequisites — [docs/03](03-build-and-release.md) Part 1

```bash
# Docker (kas-container + buildx + the fioserver image all need it)
curl -fsSL https://get.docker.com | sh
sudo usermod -aG docker "$USER"            # newgrp docker (or re-login) after
sudo apt-get install -y ostree jq tmux     # ostree: read the OS commit; jq: parse Targets; tmux: detach the build
# persistent Yocto caches on a roomy disk (makes the 2nd build minutes, not hours)
mkdir -p ~/yocto/downloads ~/yocto/sstate
```

### A2. Update‑server + key ceremony — [docs/04](04-update-server-hosting-and-keys.md)

```bash
cd update-server
cp .env.example .env            # set DNSNAME (and/or SERVER_IP) — reachable by the DEVICE
docker compose build fioserver  # builds the image carrying fioserver + fiocli + composectl
./devserver-init.sh             # TUF keys + mTLS PKI + admin — RUN ONCE
docker compose up -d            # :8080 web/API, :8443 device gateway
# back up the datadir volume now, and change the admin password in the UI
cd ..
```

### A3. Log the admin CLI in — [docs/03](03-build-and-release.md) Part 1.4

```bash
scripts/fio-login.sh --token <API_TOKEN>   # mint it in the UI; or omit --token for the device flow
scripts/release-os.sh --dry-run            # sanity check: prints the plan, touches nothing
```

---

## Phase B — Provision a board (once per device)

### B1. Build + publish the first OS, and flash the board — [docs/03](03-build-and-release.md), [docs/05](05-ota-build-and-rollout.md)

```bash
# builds the QLI image AND publishes the first OS Target to main (OS-only — no apps yet)
scripts/release-os.sh
# add the containers on top (carries the ostree hash forward) and roll both out to main:
scripts/release-app.sh --rollout all --yes
```

The flashable image is `build/work/build/tmp/deploy/images/iq-9075-evk/*.qcomflash.tar.gz` (also attached to
a GitHub Release if you passed `--gh-release`). First build is cold (hours); later builds reuse `~/yocto`.

```bash
# unpack and flash per the board's QDL/fastboot procedure
tar xzf build/work/build/tmp/deploy/images/iq-9075-evk/*.qcomflash.tar.gz
# follow the board flashing steps for your EVK (Evaluation Kit)
```

Attach a USB webcam and an HDMI (High‑Definition Multimedia Interface) display. Boot it; confirm it's on the
LAN and reachable over SSH.

### B2. Enroll the board — [docs/04](04-update-server-hosting-and-keys.md) Part 3

**Zero‑touch (if you baked a token in `kas/site.yml`, docs/03 §1.5):** nothing to do here. The board
registers itself on first boot — just watch it appear:

```bash
scripts/fiocli.sh devices list          # the board shows up on its own, no approval
```

**Manual (no token baked):** enroll it by hand over SSH:

```bash
# copy the helper to the board (it's not in the OS image), then run it THERE over SSH.
# No server host is hard-coded — you pass the one from A2's .env. --server is the :8080
# UI/API port; the :8443 gateway is baked into the sota.toml it writes.
scp scripts/fio-enroll.sh root@<board>:/tmp/
ssh root@<board> /tmp/fio-enroll.sh --server http://<your-DNSNAME>:8080 --name front-door --tag main
# approve the printed user code from the box:
scripts/fiocli.sh devices approve <user-code>
```

Either way the device ends up holding its mTLS cert and a ready `sota.toml`, polls the gateway every ~5 s,
and pulls the Target you published in B1.

### B3. Pre‑stage the per‑device bits the image doesn't carry — [docs/02](02-app-container.md)

The CPU fallback InsightFace models aren't in the image (NPU inference doesn't need them). If you want the CPU
fallback available, drop them into `/root/.insightface` on the board once. Nothing else is needed — the NPU
context binaries (IQ‑9075 / v73) are baked into the `doorbell` image.

---

## Phase C — Ship an update (and every update after)

This is the loop you'll run forever. Example: you retrained the recognizer.

### C1. Push the change (source control only — ships nothing)

```bash
git add apps/ && git commit -m "new recognizer model" && git push
```

### C2. On the box, run a release — [docs/05](05-ota-build-and-rollout.md)

```bash
git pull
# app change (the common case): build both images, bundle into a Target reusing the
# live OS commit, roll out to the front-door group. No reboot on the device.
scripts/release-app.sh --rollout front-door --yes
```

(Omit `--rollout` to upload without shipping, then roll out separately with `scripts/fiocli.sh updates
create-rollout`. The default version is a UTC timestamp, so collisions don't happen.)

### C3. Watch it land

```bash
scripts/fiocli.sh updates tail <version> --rollout front-door --until-done --timeout 30m
ssh <board> journalctl -fu aktualizr-lite      # "Downloading… Installed…" — no reboot
```

Within a poll interval the board swaps in the new containers. The enrolled roster and detection log survive —
device‑local state is never part of a Target ([docs/00](00-architecture.md), [docs/06](06-device-webserver.md)).

### C4. (Occasionally) an OS update

When you changed a Yocto layer instead, the flow is the same but with the OS lane — the running apps are
carried forward automatically, and the board reboots once into the new deployment:

```bash
git pull && scripts/release-os.sh --rollout front-door --yes
```

See [docs/05](05-ota-build-and-rollout.md) Part 2, and Part 3 for canary/ring rollouts across multiple
IQ‑9075s.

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
- `release-app.sh` dies "no `main` Target yet" → run `scripts/release-os.sh` once first (docs/05).
- A release can't reach the server → run it **on the box** (it uses localhost); check `docker compose ps` in
  `update-server/` and that `scripts/fio-login.sh` has been run.

## That's the product

You flashed a board once, mounted it by the door, and now a `git push` + one release command reaches it —
signed, over the air, in seconds for an app change. The door relay's software seam already ships (disabled by
default, [docs/07](07-door-hardware.md)); turning on a physical lock is just config + hardware, and it ships
through this very same loop.
