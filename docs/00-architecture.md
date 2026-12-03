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

1. a **reproducible OS** (Qualcomm Linux / Yocto) built and released by **a script you run on your own
   server**, not by hand;
2. a **container** carrying the app + the NPU runtime, so the app updates independently of the OS;
3. an **on‑device web dashboard** so the owner can see who's enrolled and who's been seen;
4. a **self‑hosted OTA back end** (Foundries update‑server) that signs updates and that *you* hold the keys to.

## If you've never taken a device to production, start here

A *demo* proves the idea works once, on a device sitting on your desk. A *product* has to keep working on
devices you will **never physically touch again** — in other people's homes, for years. Every shortcut that's
fine "just this once" in a demo has to become repeatable, remote, and safe. That gap is the entire reason this
repo is bigger than the app itself, and each chapter closes one piece of it:

- **You can't re‑flash a device on someone's wall** → updates must arrive remotely (docs 03–05).
- **You can't trust an update you can't verify** → *you* hold the signing keys, and the device rejects anything
  not signed by them (docs 04).
- **You can't plug a monitor into a doorbell** → the device has to report what it's doing (docs 06).
- **One bad update to every device at once bricks the whole fleet** → you roll out to one, prove it, then the
  rest (docs 05).

If a later section feels "too deep," it is almost always solving a failure you simply haven't hit yet. Skim it
now; come back when you do.

## The four actors

### 1. Your workstation + GitHub (source control)
You edit and `git push` — but a push ships **nothing**. The repo holds the app source, the compose
definitions, the Yocto layer (`meta-doorbell` + kas config), and the release scripts. There is **no CI**:
`git push` is history and backup, nothing more. A release is a separate, deliberate act (actor 2).

### 2. The build + release box (one box does everything)
A single Linux box with the heavy caches (`sstate`, `downloads`) and the `meta-qcom` checkout. It is **also**
where the update‑server runs — so a release is just a script you run **here**, by hand, when you decide to
ship: `scripts/release-os.sh` runs `kas-container` / `bitbake` to produce the **OSTree repo + flashable
image**; `scripts/release-app.sh` builds the arm64 **containers**. Each then signs a Target on the
co‑located server over `localhost` (so no host/IP for it ever lives in git). **The manual run is the safety
boundary** — nothing reaches a device until a human runs a release script. See
[docs/03](03-build-and-release.md).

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
A Dragonwing **IQ‑9075** board running QLI with the SOTA client (`aktualizr-lite`). It:

- was **enrolled once** (`fio-device-register`) and now holds a unique client cert;
- **polls** the gateway every few seconds for a Target matching its **tag** and hardware;
- **pulls** OSTree + container layers over OTA, verifying TUF signatures before applying;
- runs two containers: **`doorbell`** (inference on the HTP NPU) and **`doorbell-web`** (the `:8070`
  dashboard).

## An update, traced end to end

```
 you: edit the model / app / a layer, then `git push`   (source control — ships NOTHING)
   │
   │   …later, on the box, when YOU decide to release:  git pull, then run ONE script:
   │
   ├─▶ app or model changed ─▶ scripts/release-app.sh
   │     • buildx arm64 containers ▶ composectl bundles them, pinned by digest
   │     • reuses (carries forward) the OSTree commit the fleet already runs
   │
   ├─▶ a Yocto layer changed ─▶ scripts/release-os.sh
   │     • kas-container ▶ bitbake ▶ new OSTree commit + flashable image
   │     • reuses (carries forward) the apps the fleet already runs
   │
   ├─▶ the script calls `fiocli updates upload`:  OSTree ref + pinned compose apps,
   │     bundled and signed with your TUF keys on the co-located server, version N+1
   │
   ├─▶ create a rollout (--rollout, or scripts/fiocli.sh):  point Target N+1 at a group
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
(it's the hardest‑won part of the whole demo), and why the context binaries are **pinned to the IQ‑9075's HTP
v73** and baked into the image.

## Three kinds of state, three lifetimes

| State | Where it lives | Updated by | Survives OS update? |
|---|---|---|---|
| OS (kernel, rootfs, QLI) | OSTree deployment | OS lane (`release-os.sh`) | replaced by it |
| Apps (doorbell, web) | compose apps / OCI layers | app lane (`release-app.sh`) | yes (app lane) |
| Enrolled faces + detection log | SQLite on a host volume | the running app | **yes** — it's device‑local runtime data, never shipped |

Keep this table in mind: **enrollment is not an update**. People enrolled on the device stay on the device;
they are never signed, uploaded, or rolled out. The dashboard in [docs/06](06-device-webserver.md) reads that
device‑local state.

## Where to go next

- Want the AI story (how the model gets onto the NPU)? → [docs/01](01-ai-pipeline-insightface-aihub-iq9.md)
- Want to build and run the container? → [docs/02](02-app-container.md)
- Want the OS built & released from your own box? → [docs/03](03-build-and-release.md)
- Want the OTA back end standing up with your own keys? → [docs/04](04-update-server-hosting-and-keys.md)
- Just want to do the whole thing? → [docs/08](08-end-to-end-runbook.md)
