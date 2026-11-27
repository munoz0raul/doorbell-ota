# 05 · Build a Target, sign it, roll it out

> Goal: turn the CI artifacts from [docs/03](03-yocto-ci-github-actions.md) into a **signed Target** on your
> update‑server from [docs/04](04-update-server-hosting-and-keys.md), then **roll it out** — to one board or a
> group. This is the step that makes "a retrained model reaches the door in seconds" real. Prereqs: a running
> update‑server with an enrolled, approved device; `fiocli` logged in (docs/04 Part 4); `composectl` available
> (ships in the Foundries tooling / the dev‑shell).

A **Target** is the unit a device pulls. It bundles two things, signed together with your TUF keys:

- an **OSTree commit** — the OS half (kernel, rootfs, QLI). From the Yocto lane.
- a set of **compose apps** — the `doorbell` + `doorbell-web` containers, pinned by digest. From the app lane.

The crucial asymmetry, from [docs/00](00-architecture.md):

> **An app‑only Target does not change the OSTree commit, so the device applies it with no reboot — seconds.**
> Only a Target with a *new* OSTree commit costs a reboot. A retrained model is an app change. That's the whole
> payoff.

```
 CI artifacts (docs/03)                       update-server (docs/04)
 ──────────────────────                       ───────────────────────
 os-<board>-<sha>.zip                                 │
   └ ostree_repo ───────────────────┐                 │
 apps-<sha>.zip                      ├─ assemble ─▶ fiocli updates upload ─▶ Target vN
   └ doorbell-arm64.tar              │   (composectl)      (TUF-signed)        │
   └ doorbell-web-arm64.tar ─────────┘                                        ▼
                                                            fiocli updates create-rollout
                                                                               │
                                                      device polls :8443, pulls Target vN
```

---

## The two kinds of update (pick your lane)

| You changed… | Lane | OSTree commit | Device reboots? | Typical cadence |
|---|---|---|---|---|
| Model / app code (`apps/**`) | **App‑only** | unchanged | **No** | minutes |
| Kernel / BSP / a system lib / device tree (`kas/**`, `meta-doorbell/**`) | **Full (OS + apps)** | new | **Yes** | occasional |

Most of your day‑to‑day — a new InsightFace model, a dashboard tweak, a bug fix — is **app‑only**.

---

## Part 1 — App‑only update (the common case, no reboot)

### 1.1 Get the app images

Either download the `apps-<sha>` artifact from the Actions run (docs/03 lane A), or build locally:

```bash
# local arm64 build, resolving dorbell main → a sha for reproducibility
DORBELL_REF=$(git ls-remote https://github.com/munoz0raul/dorbell refs/heads/main | cut -f1)
docker buildx build --platform linux/arm64 \
  --build-arg DORBELL_REF="$DORBELL_REF" \
  -t doorbell:"$DORBELL_REF" --output type=oci,dest=doorbell-arm64.tar apps/doorbell
docker buildx build --platform linux/arm64 \
  -t doorbell-web:latest --output type=oci,dest=doorbell-web-arm64.tar apps/doorbell-web
```

### 1.2 Find the OSTree commit the device is already running

An app‑only Target must declare the OSTree hash the device currently runs, so the server knows the OS half
isn't changing. On the device:

```bash
ostree admin status | awk '/\*/{print $2}'   # the booted commit hash
```

### 1.3 Assemble, sign, upload

`scripts/stage-app.py` wraps the exact upstream flow (`composectl publish`/`pull` → `fiocli updates upload`).
Run it from a host that can reach your update‑server's registry and API:

```bash
./scripts/stage-app.py \
  --server http://doorbell-ota.lan:8080 \
  --tag main \
  --version "$(date +%Y%m%d%H%M)" \
  --ostree-hash <commit-from-1.2> \
  --app doorbell=doorbell-arm64.tar \
  --app doorbell-web=doorbell-web-arm64.tar \
  --compose apps/doorbell/docker-compose.yml \
  --compose apps/doorbell-web/docker-compose.yml
```

What it does, mirroring `docs/build-an-update.md` upstream:

1. **loads** each OCI archive and **pushes** it into the update‑server's registry under its digest;
2. `composectl publish` + `composectl pull` to assemble a signed **apps directory** with the images pinned by
   `@sha256:…` (so the Target can never drift to a different image than you tested);
3. `fiocli updates upload <tag> <version> <dir> --ostree-hash <hash> --apps doorbell=<sha> …` — the server
   generates and **TUF‑signs** the Target automatically.

> **Why `--ostree-hash` is mandatory here:** without an `ostree_repo` in the upload, the server can't probe the
> OS commit, and an app‑only Target *must* match the commit already on the device — otherwise the device has no
> valid OS to pair the apps with. Get it wrong and the device won't apply the Target.

### 1.4 Roll it out

Uploading a Target does **not** move any device to it. You create a **rollout** naming who gets it:

```bash
# a single board by UUID (find UUIDs with `fiocli devices list`)
fiocli updates create-rollout main <version> --name front-door-only --uuids <device-uuid>

# or everything on the tag
fiocli updates create-rollout main <version> --name all-main
```

Watch it land:

```bash
fiocli updates tail <version> --rollout front-door-only --until-done --timeout 30m
# on the device, in parallel:
journalctl -fu aktualizr-lite      # "Downloading… Installed… no reboot"
```

Within one poll interval (~5 s) the board pulls the new containers and restarts just them. The dashboard on
`:8070` keeps its enrolled roster — that's device‑local state, never part of a Target (docs/00, docs/06).

---

## Part 2 — Full OS update (new OSTree commit, reboots once)

When the Yocto lane produced a new OS (`os-<board>-<sha>` artifact):

```bash
# unpack the artifact's ostree_repo next to the apps you want paired with it
tar xzf iq-9075-evk-ostree_repo.tgz        # → ./ostree_repo

./scripts/stage-app.py \
  --server http://doorbell-ota.lan:8080 \
  --tag main \
  --version "$(date +%Y%m%d%H%M)" \
  --ostree-repo ./ostree_repo \
  --hardware-id iq-9075-evk \
  --app doorbell=doorbell-arm64.tar \
  --app doorbell-web=doorbell-web-arm64.tar \
  --compose apps/doorbell/docker-compose.yml \
  --compose apps/doorbell-web/docker-compose.yml
```

Here the server probes the OSTree commit from the repo, so you pass `--ostree-repo` instead of `--ostree-hash`
(and `--hardware-id` since there's no FoundriesFactory to infer it from). Roll it out exactly as in 1.4. This
time the device writes a **new OSTree deployment and reboots into it**, bringing the paired apps with it.

---

## Part 3 — Per‑board targeting (don't let "last wins" bite you)

Two boards (IQ‑9075 and the IQ‑8275 parity board) on the **same tag** both become eligible for the newest
Target on that tag. The app image is multi‑arch‑safe and the context binary is auto‑selected at runtime
(docs/01), so the *same app Target* is fine for both. But a **full OS** Target is board‑specific — an IQ‑9075
OSTree commit must never reach an IQ‑8275. Two ways to keep them apart:

- **Per‑board rollouts by UUID** — upload one Target per board's hardware, then `create-rollout --uuids` only
  the matching device(s). Explicit, and what this tutorial defaults to.
- **Per‑board tags** — enroll each board on a distinct tag (`main-9075`, `main-8275`) and upload OS Targets
  under the matching tag. Cleaner at fleet scale.

Either way, the server pins each app image by digest, so a rollout can never substitute an image you didn't
stage.

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| Device ignores the new Target | Tag mismatch, or app‑only `--ostree-hash` ≠ booted commit | Check `fiocli devices list` tag vs upload tag; re‑read the booted hash (1.2) |
| `fiocli updates upload` rejected: version collision | That version already exists for the tag | Bump `--version` (the timestamp scheme avoids this) |
| App update tried to reboot | You passed an `--ostree-repo` (full Target) when you meant app‑only | Use `--ostree-hash` with the *current* commit for app‑only |
| Device pulls but containers fail on the NPU | Image/firmware version skew (docs/02), not an OTA problem | Confirm the smoke test in docs/02 on that board first |
| Rollout created, nothing happens | aktualizr‑lite not polling / gateway unreachable | `journalctl -fu aktualizr-lite`; re‑check docs/04 gateway reachability |

## Where to go next

- Put it all together from a blank board: [docs/08 · end‑to‑end runbook](08-end-to-end-runbook.md)
- The physical door relay (deferred): [docs/07 · door hardware](07-door-hardware.md)
