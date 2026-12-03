# 05 · Build a Target, sign it, roll it out

> Goal: understand what a **Target** is, publish one with the release scripts from
> [docs/03](03-build-and-release.md), and **roll it out** — to one board or the whole fleet. This is the step
> that makes "a retrained model reaches the door in seconds" real. Prereqs: a running update‑server with an
> enrolled, approved device ([docs/04](04-update-server-hosting-and-keys.md)); `scripts/fio-login.sh` done
> once.

> **Why not just push the new version to every device?** Because if that version is broken, you've just
> bricked every device at once — devices you can't physically reach. Real fleets update in **stages**: ship to
> one device, confirm it's healthy, then widen to the rest. This chapter covers the thing a device actually
> downloads (a signed **Target**) and how to roll it out without betting the whole fleet on one release. Keep
> the payoff in mind as you read: because the app and the OS (Operating System) travel in separate lanes, a
> retrained model reaches the field in **seconds, with no reboot** — only a genuine OS change costs a reboot.

A **Target** is the unit a device pulls. It bundles two things, signed together with your TUF keys:

- an **OSTree commit** — the OS half (kernel, rootfs, QLI). From the OS lane.
- a set of **compose apps** — the `doorbell` + `doorbell-web` containers, pinned by digest. From the app lane.

The crucial asymmetry, from [docs/00](00-architecture.md):

> **An app‑only Target does not change the OSTree commit, so the device applies it with no reboot — seconds.**
> Only a Target with a *new* OSTree commit costs a reboot. A retrained model is an app change. That's the whole
> payoff.

The two release scripts encode exactly this. Each changes **one half** of the Target and **carries the other
half forward** from the current newest `main` Target — so you never have to tell the app lane which OS commit
to pair with, or the OS lane which apps are live. They read it from the server.

```
 release-os.sh                                   release-app.sh
 ─────────────                                   ──────────────
 build OS ─▶ ostree_repo ─┐                      buildx arm64 ─▶ composectl ─┐
 carry apps forward ──────┤                      carry ostree hash forward ──┤
                          ▼                                                  ▼
                 fiocli updates upload  ──▶  Target vN (TUF-signed)  ◀── fiocli updates upload
                                                     │
                                     fiocli updates create-rollout (or --rollout)
                                                     │
                                      device polls :8443, pulls Target vN
```

Everything below runs **on the box** (the scripts talk to the server over localhost; `scripts/fiocli.sh` is
the in‑container `fiocli` for ad‑hoc queries).

---

## The two kinds of update (pick your lane)

| You changed… | Lane | Script | OSTree commit | Device reboots? | Typical cadence |
|---|---|---|---|---|---|
| Model / app code (`apps/**`) | **App‑only** | `release-app.sh` | carried forward | **No** | minutes |
| Kernel / BSP / a system lib / device tree (`kas/**`, `meta-doorbell/**`) | **Full (OS)** | `release-os.sh` | new | **Yes** | occasional |

Most of your day‑to‑day — a new InsightFace model, a dashboard tweak, a bug fix — is **app‑only**.

---

## Part 1 — App‑only update (the common case, no reboot)

One command builds both arm64 images, bundles them into a signed Target that reuses the OS commit the fleet
already runs, and (optionally) rolls it out:

```bash
scripts/release-app.sh --rollout front-door --yes
```

What it does (full mechanics in [docs/03](03-build-and-release.md) Part 2):

1. **reads the ostree hash to reuse** from the latest `main` Target — so the app‑only Target declares the OS
   commit the fleet already runs, and the device knows the OS half isn't changing. (Dies with "run
   release-os.sh first" if no OS Target exists yet.)
2. **`buildx`** builds `doorbell` (pinning `dorbell`'s `main` → a sha for reproducibility) and `doorbell-web`
   for arm64, pushing them to the scratch registry and exporting OCI layers;
3. **`composectl publish`+`pull`** pins each image by `@sha256:…` and bundles the app content into the upload
   dir (so the Target can never drift to an image you didn't build);
4. **`fiocli updates upload main <version> <dir> --ostree-hash <hash> --hardware-id iq-9075-evk`** — the
   server TUF‑signs the Target.

> **Why the ostree hash is carried, not probed:** an app‑only upload has no `ostree_repo` for the server to
> read, and the apps *must* pair with the commit already on the device. The script reads that commit from the
> live `main` Target for you — get it wrong by hand and the device has no valid OS to pair the apps with, and
> won't apply the Target.

Pin an exact app commit instead of `main` with `--dorbell-ref <sha>`. Omit `--rollout` to upload without
shipping, then roll out separately (Part 3).

---

## Part 2 — Full OS update (new OSTree commit, reboots once)

When a Yocto layer changed (`kas/**`, `meta-doorbell/**`), build and publish the OS half — the **running apps
are carried forward** automatically from the current `main` Target, so the device keeps the exact containers
it had, on a new OS:

```bash
scripts/release-os.sh --rollout front-door --yes          # build + publish + roll out
# or, to publish the last build without rebuilding:
scripts/release-os.sh --no-build --rollout front-door --yes
```

Here the upload dir contains the `ostree_repo`, so the server **probes** the OS commit and hardware‑id from
it (no `--ostree-hash` needed). Roll it out exactly as an app update. This time the device writes a **new
OSTree deployment and reboots into it**, bringing the carried‑forward apps with it.

> The first `main` Target has no apps to carry forward yet — `release-os.sh` publishes an OS‑only Target and
> warns you. Follow it with `release-app.sh` to add the containers; from then on each lane carries the other.

---

## Part 3 — Targeting specific devices (staged rollouts)

Publishing a Target does **not** move any device to it — a **rollout** names who gets it. The release scripts
take `--rollout <group>` (or `--rollout all`); for finer control, drive rollouts directly with
`scripts/fiocli.sh`.

> **A rollout must name real devices.** This `fioserver` build dropped the old implicit "all" wave:
> `create-rollout` now **requires** `--groups` or `--uuids`. So a rollout can only exist *after* there's
> something to target — a device UUID (post‑enrollment) or a non‑empty group. `--rollout all` in the release
> scripts resolves to "every currently‑enrolled device, by UUID"; with **zero** devices enrolled it prints a
> warning and skips (there is nobody to roll out to yet). This is why Phase B publishes the first OS Target
> *before* the board enrolls — the board flashes the very same ostree commit the Target carries, so on first
> check‑in it is already in sync; the first real rollout happens once a device exists to name.

Every IQ‑9075 enrolled on `main` is eligible for the newest Target on `main` — all identical hardware, so one
Target is correct for the whole fleet. You still usually don't want *every* device to jump at once:

- **Canary first** — roll out to one board's group, verify it (`scripts/fiocli.sh updates tail`, the
  dashboard, the NPU smoke test), then roll out to the rest. The safe default.
- **Rings by group** — put a few boards in a `canary` group and the rest in `production`; roll out to
  `canary` first, promote once it's proven.

```bash
# publish without shipping, then roll out in stages:
scripts/release-app.sh                                     # uploads Target vN, no rollout
scripts/fiocli.sh updates create-rollout <version> canary-vN     --groups canary
#   …verify the canary, then:
scripts/fiocli.sh updates create-rollout <version> production-vN --groups production
```

Either way, the server pins each app image by digest, so a rollout can never substitute an image you didn't
build.

---

## Watch it land

```bash
scripts/fiocli.sh updates tail <version> --rollout <name> --until-done --timeout 30m
# on the device, in parallel:
journalctl -fu aktualizr-lite      # "Downloading… Installed…" — no reboot for an app update
```

Within one poll interval (~5 s) the board pulls the new containers and restarts just them. The dashboard on
`:8070` keeps its enrolled roster — that's device‑local state, never part of a Target
([docs/00](00-architecture.md), [docs/06](06-device-webserver.md)).

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `release-app.sh` dies: "no `main` Target yet" | No OS Target to carry an ostree hash from | Run `scripts/release-os.sh` once first |
| Device ignores the new Target | Tag mismatch, or it's not in the rollout's group | `scripts/fiocli.sh devices list` — check tag + group vs the rollout |
| `updates upload` rejected: version collision | That version already exists for the tag | Re‑run (the default timestamp version avoids this) or pass `--version` |
| Device pulls but containers fail on the NPU | Image/firmware version skew (docs/02), not an OTA problem | Confirm the smoke test in docs/02 on that board first |
| Rollout created, nothing happens | aktualizr‑lite not polling / gateway unreachable | `journalctl -fu aktualizr-lite`; re‑check docs/04 gateway reachability |

## Where to go next

- Put it all together from a blank board: [docs/08 · end‑to‑end runbook](08-end-to-end-runbook.md)
- The physical door relay (seam ships, disabled): [docs/07 · door hardware](07-door-hardware.md)
