<div align="center">

# Doorbell‑OTA

### From demo to **product**: a face‑recognition doorbell on Qualcomm® Dragonwing™ that updates itself over the air.

A complete, **step‑by‑step reference** for building a real edge‑AI product — not just the app, but the
*whole machine around it*: a reproducible **Yocto** OS **built and released from your own server by a
script** (no CI), a self‑hosted **Foundries.io update‑server** with its full key ceremony, the AI app
shipped as a **container**, and an **on‑device web dashboard** of who's enrolled and who's been seen.

</div>

---

> **What this repo is.** The [`munoz0raul/dorbell`](https://github.com/munoz0raul/dorbell) repo shows the
> *demo*: InsightFace detection + recognition on the HTP NPU (Neural Processing Unit), full‑screen on an
> HDMI display. This repo shows what it takes to turn that demo into something you could **ship and
> maintain in the field**: a device you flash once and then update forever, over the air, from a `git push`.
>
> Every section is written as a runbook. If you are building your own Dragonwing product, you should be
> able to follow it top to bottom and end up with the same working system.

> **Who this is for.** You're comfortable with Python and Docker, but you've never taken a device all the
> way to production — never signed an over‑the‑air update, built a Yocto image, or managed a fleet of devices
> in the field. That's exactly who this is written for. Every chapter opens with *why* that piece is needed in
> a real product and what breaks without it, then goes deep — and the deep parts are clearly marked, so you can
> skim first and come back when you hit that specific wall.

## The product

Point a USB webcam at your door. The doorbell runs face detection + recognition entirely on the edge:

- **Known face → door unlocks.** Unknown face → stays locked. (The relay/GPIO software seam
  [ships disabled](docs/07-door-hardware.md) — this repo builds everything up to the "unlock" decision, and
  the physical lock is opt‑in config + wiring.)
- **Self‑enrollment** by showing a LinkedIn QR code — no laptop, no re‑flash.
- **An on‑device web dashboard** at `http://<board>:8070` lists everyone enrolled and logs every
  detection with a thumbnail and timestamp — so the owner can see *who the door saw*, from their phone,
  on the same network.
- **Updates ship over the air.** A new model, a new app version, or a whole new OS image reaches the
  field device the same way: you run one release script on your server, it builds and the update‑server
  signs it, the device pulls it. (`git push` is just source control — it ships nothing by itself.)

## The architecture at a glance

```
         you ── git push ──▶  GitHub   (source control only — ships NOTHING)
                                 │
                                 │   git pull, then — on the box, by hand — ONE script:
                                 ▼
  ┌──────────────────── your build + release box (one machine) ────────────────────┐
  │                                                                                 │
  │   scripts/release-os.sh          scripts/release-app.sh                         │
  │   kas-container ▶ bitbake         buildx arm64 ▶ composectl                      │
  │     └ OSTree repo + image           └ doorbell / doorbell-web, pinned by digest  │
  │              └──────────────┬──────────────┘                                    │
  │                             ▼                                                    │
  │              ┌────────────────────────────┐   signs every Target with TUF       │
  │              │  Foundries update-server    │   (The Update Framework) keys;      │
  │              │  (fioserver, co-located)    │   mints per-device mTLS creds.      │
  │              │  :8080 web/API  :8443 gw    │   reached over localhost — no       │
  │              └──────────────┬─────────────┘   host/IP in git.                    │
  └─────────────────────────────┼───────────────────────────────────────────────────┘
                                 │  OTA  (aktualizr-lite polls :8443, mTLS)
                                 ▼
                 ┌────────────────────────────┐   IQ-9075 EVK (HTP v73)
                 │  Dragonwing IQ-9075 in field│   • doorbell  → HTP NPU inference
                 │  QLI + containers:          │   • doorbell-web → :8070 dashboard
                 │    doorbell / doorbell-web  │
                 └────────────────────────────┘
```

Three independent update lanes, one delivery path:

| You change… | You run… | Device applies… | Reboot? |
|---|---|---|---|
| the Python app / model | `release-app.sh` → a container image | an **app** update | no |
| a Yocto layer (`meta-doorbell`, kernel, BSP) | `release-os.sh` → an **OSTree** image | an **OS** update | yes |
| who's enrolled | nothing — runtime state | n/a (stays on device) | no |

## Follow the tutorial in order

Each doc is self‑contained but they build on each other. Newcomers: read **00** then **08**, then dig in.

| # | Doc | What you'll have at the end |
|---|-----|-----------------------------|
| 00 | [**Architecture & the product**](docs/00-architecture.md) | A mental model of every box above and how a `git push` becomes a field update. |
| 01 | [**AI pipeline: InsightFace → AI Hub → IQ9**](docs/01-ai-pipeline-insightface-aihub-iq9.md) | The two NPU context binaries for the IQ‑9075 (v73), reproducibly compiled and quantized. |
| 02 | [**The app as a container**](docs/02-app-container.md) | `doorbell` + `doorbell-web` images that reach the HTP from inside Docker. |
| 03 | [**Build & release on your own server**](docs/03-build-and-release.md) | One box, two commands (`release-os.sh` / `release-app.sh`) — no CI; a release is a deliberate run you make, over localhost. |
| 04 | [**Update‑server: hosting + the key ceremony**](docs/04-update-server-hosting-and-keys.md) | A running `fioserver` with its TUF root, PKI, and admin — and *you* holding the keys. |
| 05 | [**Building & rolling out OTA updates**](docs/05-ota-build-and-rollout.md) | A device that pulls a new app version within seconds of your rollout. |
| 06 | [**On‑device web dashboard**](docs/06-device-webserver.md) | `http://<board>:8070` — enrolled people + a live detection log. |
| 07 | [**Opening the door (hardware)**](docs/07-door-hardware.md) | The GPIO/relay seam — ships disabled by default; enable with env + wiring. |
| 08 | [**End‑to‑end runbook**](docs/08-end-to-end-runbook.md) | The whole thing, start to finish, as one checklist. |

## Repository layout

```
doorbell-ota/
├── docs/                     the tutorial (start at 00)
├── apps/
│   ├── doorbell/             the AI app as an OTA compose app (NPU inference)
│   └── doorbell-web/         the on-device dashboard (:8070)
├── update-server/            self-hosted Foundries fioserver: compose, Dockerfile, key ceremony
├── kas/                      board build config (doorbell overlay on QLI)
├── scripts/                  the release lane: release-os.sh, release-app.sh,
│                             fio-login.sh, fiocli.sh, lib-release.sh (+ provisioning helpers)
└── DECISIONS.md              assumptions made while building this, and open questions
```

## Status & provenance

This tutorial distills work that is already proven end‑to‑end:

- The **demo** — model porting, the container NPU plumbing, IQ‑9075 (v73) support — lives in
  [`munoz0raul/dorbell`](https://github.com/munoz0raul/dorbell) and is consolidated here in docs 01–02.
- The **self‑hosted Foundries OTA pattern** (update‑server, poll/build, aktualizr‑lite, staged
  rollouts) was validated in [`munoz0raul/electronica-voice-workshop`](https://github.com/munoz0raul/electronica-voice-workshop)
  and is re‑applied here to the doorbell, with build + release consolidated onto one server you own and
  driven by a script instead of CI.

See [DECISIONS.md](DECISIONS.md) for the choices made while assembling this and the questions still open.

---

<div align="center">
<sub>Qualcomm and Dragonwing are trademarks of Qualcomm Incorporated. This is an independent reference project.</sub>
</div>
