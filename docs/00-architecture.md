# 00 · Architecture & the product

> Read this first. It gives you the mental model every other doc assumes. If you only read two docs, read
> this one and [the end‑to‑end runbook](08-end-to-end-runbook.md).

## What we are building

A **face‑recognition doorbell that behaves like a product**: you flash a board once, mount it by the door,
and from then on everything — a smarter model, a bug fix, a whole new OS — reaches it **over the air**, signed,
without anyone touching the device again.

The *application* (detect faces, recognize enrolled people, decide unlock/deny, let people self‑enroll with a
QR code) is already built and documented in [`munoz0raul/dorbell`](https://github.com/munoz0raul/dorbell).
This repo is about the **product machine around it**:

1. a **reproducible OS** (Qualcomm Linux / Yocto) built by **CI**, not by hand;
2. a **container** carrying the app + the NPU runtime, so the app updates independently of the OS;
3. an **on‑device web dashboard** so the owner can see who's enrolled and who's been seen;
4. a **self‑hosted OTA back end** (Foundries update‑server) that signs updates and that *you* hold the keys to.

## The four actors

### 1. Your workstation + GitHub (the source of truth)
Everything starts from `git push`. You never hand‑build or hand‑copy to the device. The repo holds the app
source, the compose definitions, the Yocto layer (`meta-demo` + kas config), and the CI workflows.

### 2. The build server (your Yocto factory)
A Linux box with the heavy caches (`sstate`, `downloads`) and the `meta-qcom` checkout. A **self‑hosted
GitHub Actions runner** lives here. When OS layers change, GitHub dispatches the job to this runner, it runs
`kas-container` / `bitbake`, and the resulting **OSTree repo + flashable image** is the artifact. App‑only
changes don't need it — they build as arm64 containers (on the runner or any arm64 builder). See
[docs/03](03-yocto-ci-github-actions.md).

### 3. The update‑server (your Foundries, self‑hosted)
A single Go binary, `fioserver`, run under Docker Compose. It is the thing a hosted FoundriesFactory would
be, but on **your** infrastructure:

- **`:8080`** — web UI + REST API (`/v1`). You log in, see devices, upload Targets, create rollouts.
- **`:8443`** — the **device gateway** (mutual‑TLS). Devices talk only to this, only with a client cert the
  server minted for them.
- It owns the **TUF** (The Update Framework) keys that **sign every Target**, and the **PKI root** that mints
  each device's mTLS identity. Its `datadir/` is the crown jewels — back it up, never commit it. See
  [docs/04](04-update-server-hosting-and-keys.md).

### 4. The device in the field
A Dragonwing board (IQ‑9075 primary, IQ‑8275 at parity) running QLI with the SOTA client
(`aktualizr-lite`). It:

- was **enrolled once** (`fio-device-register`) and now holds a unique client cert;
- **polls** the gateway every few seconds for a Target matching its **tag** and hardware;
- **pulls** OSTree + container layers over OTA, verifying TUF signatures before applying;
- runs two containers: **`doorbell`** (inference on the HTP NPU) and **`doorbell-web`** (the `:8070`
  dashboard).

## A `git push`, traced end to end

```
 you: edit the model / app / a layer, then `git push`
   │
   ├─▶ GitHub Actions decides what changed:
   │     • app or model only ───────────▶ build container image(s)            (lane A)
   │     • meta-demo / kernel / BSP ─────▶ dispatch Yocto build to build box  (lane B)
   │
   ├─▶ artifacts land where the update-server can read them
   │     • OCI image tarballs (apps)   • OSTree commit (OS)
   │
   ├─▶ stage a Target:  an OSTree ref + the pinned compose apps, bundled and
   │     signed with your TUF keys, uploaded to the update-server, version N+1
   │
   ├─▶ create a rollout:  point Target N+1 at a device group (or a single UUID)
   │
   └─▶ device checks in (every ~5 s), sees a newer matching Target, pulls it:
         • app-only change  → new containers start, NO reboot   (seconds)
         • OS change        → new OSTree deployment, reboots into it
```

The payoff line: **a retrained model is an *app* update — no reboot, no re‑flash, seconds to the field.**
Only a genuine OS change (kernel, a system library, a new device‑tree) costs a reboot.

## Why containers for the app (and the NPU wrinkle)

Baking the app into the OS image would mean a full Yocto rebuild + an OS update (reboot) for every Python
change. Instead the app is a container, delivered as a compose app, updated in its own lane. The catch on
Qualcomm hardware is that reaching the **HTP NPU** from inside a container needs specific host plumbing —
the FastRPC libraries, the DSP shell directory, the DMA‑heap device nodes, and a QNN build whose version
matches the board firmware. [docs/02](02-app-container.md) covers exactly how the `doorbell` image does this
(it's the hardest‑won part of the whole demo), and why the context binaries are **per‑HTP‑version** and baked
in for both boards.

## Three kinds of state, three lifetimes

| State | Where it lives | Updated by | Survives OS update? |
|---|---|---|---|
| OS (kernel, rootfs, QLI) | OSTree deployment | lane B (Yocto CI) | replaced by it |
| Apps (doorbell, web) | compose apps / OCI layers | lane A (container CI) | yes (app lane) |
| Enrolled faces + detection log | SQLite on a host volume | the running app | **yes** — it's device‑local runtime data, never shipped |

Keep this table in mind: **enrollment is not an update**. People enrolled on the device stay on the device;
they are never signed, uploaded, or rolled out. The dashboard in [docs/06](06-device-webserver.md) reads that
device‑local state.

## Where to go next

- Want the AI story (how the model gets onto the NPU)? → [docs/01](01-ai-pipeline-insightface-aihub-iq9.md)
- Want to build and run the container? → [docs/02](02-app-container.md)
- Want the OS built by CI? → [docs/03](03-yocto-ci-github-actions.md)
- Want the OTA back end standing up with your own keys? → [docs/04](04-update-server-hosting-and-keys.md)
- Just want to do the whole thing? → [docs/08](08-end-to-end-runbook.md)
