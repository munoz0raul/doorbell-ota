<div align="center">

# Doorbell‑OTA

### From demo to **product**: a face‑recognition doorbell on Qualcomm® Dragonwing™ that updates itself over the air.

A complete, **step‑by‑step reference** for building a real edge‑AI product — not just the app, but the
*whole machine around it*: a reproducible **Yocto** OS built by **CI**, a self‑hosted **Foundries.io
update‑server** with its full key ceremony, the AI app shipped as a **container**, and an **on‑device
web dashboard** of who's enrolled and who's been seen.

</div>

---

> **What this repo is.** The [`munoz0raul/dorbell`](https://github.com/munoz0raul/dorbell) repo shows the
> *demo*: InsightFace detection + recognition on the HTP NPU (Neural Processing Unit), full‑screen on an
> HDMI display. This repo shows what it takes to turn that demo into something you could **ship and
> maintain in the field**: a device you flash once and then update forever, over the air, from a `git push`.
>
> Every section is written as a runbook. If you are building your own Dragonwing product, you should be
> able to follow it top to bottom and end up with the same working system.

## The product

Point a USB webcam at your door. The doorbell runs face detection + recognition entirely on the edge:

- **Known face → door unlocks.** Unknown face → stays locked. (The relay/GPIO wiring is
  [deferred](docs/07-door-hardware.md) — this repo builds everything up to the "unlock" decision.)
- **Self‑enrollment** by showing a LinkedIn QR code — no laptop, no re‑flash.
- **An on‑device web dashboard** at `http://<board>:8070` lists everyone enrolled and logs every
  detection with a thumbnail and timestamp — so the owner can see *who the door saw*, from their phone,
  on the same network.
- **Updates ship over the air.** A new model, a new app version, or a whole new OS image reaches the
  field device the same way: you push to git, CI builds it, the update‑server signs it, the device pulls it.

## The architecture at a glance

```
            you ── git push ──▶  GitHub
                                   │
            ┌──────────────────────┼───────────────────────────┐
            │  GitHub Actions      │                            │
            ▼                      ▼                            ▼
  ┌───────────────────┐   ┌────────────────────┐    ┌────────────────────┐
  │ self-hosted runner │   │ arm64 app builder  │    │  (OS layers change) │
  │ on YOUR build box  │   │  builds containers │    │  → full Yocto build │
  │  kas-container +   │   │  doorbell +        │    └─────────┬──────────┘
  │  bitbake  (Yocto)  │   │  doorbell-web      │              │
  └─────────┬─────────┘   └─────────┬──────────┘              │
            │  OSTree repo          │  OCI images              │
            └───────────┬───────────┴──────────────────────────┘
                        ▼
            ┌────────────────────────────┐        signs every Target with TUF
            │  Foundries update-server    │◀──────  (The Update Framework) keys
            │  (fioserver, self-hosted)   │         mints per-device mTLS creds
            │  :8080 web/API  :8443 gw    │
            └──────────────┬─────────────┘
                           │  OTA  (aktualizr-lite polls, mTLS)
                           ▼
            ┌────────────────────────────┐
            │  Dragonwing board in field  │   IQ-9075 (HTP v73) or IQ-8275 (v75)
            │  QLI + containers:          │   • doorbell  → HTP NPU inference
            │    doorbell / doorbell-web  │   • doorbell-web → :8070 dashboard
            └────────────────────────────┘
```

Three independent update lanes, one delivery path:

| You change… | CI builds… | Device applies… | Reboot? |
|---|---|---|---|
| the Python app / model | a container image | an **app** update | no |
| a Yocto layer (`meta-demo`, kernel, BSP) | an **OSTree** image | an **OS** update | yes |
| who's enrolled | nothing — runtime state | n/a (stays on device) | no |

## Follow the tutorial in order

Each doc is self‑contained but they build on each other. Newcomers: read **00** then **08**, then dig in.

| # | Doc | What you'll have at the end |
|---|-----|-----------------------------|
| 00 | [**Architecture & the product**](docs/00-architecture.md) | A mental model of every box above and how a `git push` becomes a field update. |
| 01 | [**AI pipeline: InsightFace → AI Hub → IQ9**](docs/01-ai-pipeline-insightface-aihub-iq9.md) | The two NPU context binaries per board, reproducibly compiled and quantized. |
| 02 | [**The app as a container**](docs/02-app-container.md) | `doorbell` + `doorbell-web` images that reach the HTP from inside Docker. |
| 03 | [**Yocto build in CI (self‑hosted runner)**](docs/03-yocto-ci-github-actions.md) | A GitHub Action that builds your QLI image on your own build server and ships the artifact back. |
| 04 | [**Update‑server: hosting + the key ceremony**](docs/04-update-server-hosting-and-keys.md) | A running `fioserver` with its TUF root, PKI, and admin — and *you* holding the keys. |
| 05 | [**Building & rolling out OTA updates**](docs/05-ota-build-and-rollout.md) | A device that pulls a new app version within seconds of your rollout. |
| 06 | [**On‑device web dashboard**](docs/06-device-webserver.md) | `http://<board>:8070` — enrolled people + a live detection log. |
| 07 | [**Opening the door (hardware)**](docs/07-door-hardware.md) | The GPIO/relay plan — deliberately deferred; the hook is specified. |
| 08 | [**End‑to‑end runbook**](docs/08-end-to-end-runbook.md) | The whole thing, start to finish, as one checklist. |

## Repository layout

```
doorbell-ota/
├── docs/                     the tutorial (start at 00)
├── apps/
│   ├── doorbell/             the AI app as an OTA compose app (NPU inference)
│   └── doorbell-web/         the on-device dashboard (:8070)
├── update-server/            self-hosted Foundries fioserver: compose, Dockerfile, key ceremony
├── .github/workflows/        Yocto-on-build-server CI + arm64 app-image CI
├── kas/                      board build config (doorbell overlay on QLI)
├── scripts/                  provisioning + rollout helpers
└── DECISIONS.md              assumptions made while building this, and open questions
```

## Status & provenance

This tutorial distills work that is already proven end‑to‑end:

- The **demo** — model porting, the container NPU plumbing, IQ‑8275 **and** IQ‑9075 support — lives in
  [`munoz0raul/dorbell`](https://github.com/munoz0raul/dorbell) and is consolidated here in docs 01–02.
- The **self‑hosted Foundries OTA pattern** (update‑server, poll/build, aktualizr‑lite, per‑board
  rollouts) was validated in [`munoz0raul/electronica-voice-workshop`](https://github.com/munoz0raul/electronica-voice-workshop)
  and is re‑applied here to the doorbell, with CI moved onto a real build server.

See [DECISIONS.md](DECISIONS.md) for the choices made while assembling this and the questions still open.

---

<div align="center">
<sub>Qualcomm and Dragonwing are trademarks of Qualcomm Incorporated. This is an independent reference project.</sub>
</div>
