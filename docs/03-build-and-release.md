# 03 · Build & release on your own server — no CI, one box, one command

> Goal: understand the **release model** this repo uses — how a change in git becomes a signed update on the
> device — and set up the single box that does all of it. Prereqs: [docs/00](00-architecture.md) for the
> two‑lane model; [docs/02](02-app-container.md) for what the app lane builds.

> **Why not just build on your laptop and copy it over?** Fine for a demo; not for a product. Shipping to real
> devices needs two things a laptop‑and‑copy workflow can't give you: builds that are **reproducible** (the same
> inputs always produce the same image, so months later you can prove what shipped and reproduce a bug) and a
> release step that is **deliberate** (nothing reaches a live device by accident). This chapter sets up one
> machine to do both. The choice that surprises people — **no automated CI/CD** (Continuous Integration /
> Continuous Delivery) — is on purpose: the machine that *signs* your updates is the most security‑sensitive
> thing you own, so a human running one command by hand *is* the safety gate. **New to Yocto or embedded
> builds?** You don't need to understand the build internals to use this — Part 4 is a troubleshooting reference
> you can skip until a build actually breaks.

There is **no GitHub Actions, no runner, no webhook** in this project. That is a deliberate choice, not a gap.

A Yocto build is heavy and stateful (tens of GB of `sstate` + `downloads`, a `meta-qcom` checkout, hours
cold). The update‑server holds your **TUF** (The Update Framework) signing keys — the crown jewels. Wiring a
CI system to *automatically* sign and ship on every push means a WIP commit is one mistake away from the
field, and it means your signing box is reachable by a webhook. So instead:

> **`git push` is source control. A release is a deliberate script you run, on the box, by hand.**
> The manual step **is** the safety boundary — nothing reaches a device until a human runs a release script.

One Ubuntu box does everything: the Yocto build, the container builds, **and** it hosts the update‑server.
Because the release scripts run *on* that same box, they talk to the server over `localhost` — so no
hostname, IP, or credential for it ever needs to live in git.

```
 you ── git push ──▶  GitHub  (source control ONLY — nothing ships)
                         │
                         │  (on the box, when YOU decide to release:)
                         ▼
 ┌───────────────────────── your build + release box ─────────────────────────┐
 │  git pull                                                                   │
 │                                                                             │
 │  scripts/release-os.sh   ─▶ build-os.sh ▶ kas-container ▶ bitbake           │
 │     │                         caches: ~/yocto/{downloads,sstate}            │
 │     │                         output: ostree_repo + *.qcomflash.tar.gz      │
 │     └─▶ fiocli updates upload ──┐                                           │
 │                                 │                                           │
 │  scripts/release-app.sh  ─▶ buildx arm64 ▶ composectl publish/pull          │
 │     └─▶ fiocli updates upload ──┤                                           │
 │                                 ▼                                           │
 │                    ┌────────────────────────┐   signs each Target with     │
 │                    │  fioserver (localhost)  │   YOUR TUF keys; mints        │
 │                    │  :8080 API  :8443 gw    │   per-device mTLS creds       │
 │                    └───────────┬────────────┘                              │
 └────────────────────────────────┼───────────────────────────────────────────┘
                                   │  OTA (aktualizr-lite polls :8443, mTLS)
                                   ▼
                        Dragonwing IQ-9075 in the field
```

Everything past `fiocli updates upload` is [docs/04](04-update-server-hosting-and-keys.md) (standing the
server up) and [docs/05](05-ota-build-and-rollout.md) (what a Target is and how a rollout reaches a device).
This chapter is about the box and the two release commands.

---

## Part 1 — The box, once

A single Linux host (Ubuntu 24.04 here) with room for the caches (~50 GB cold) and LAN reachability to the
device. It needs exactly four things on it.

### 1.1 Docker + host tools

```bash
# Docker (kas-container runs bitbake inside a pinned container; buildx builds arm64;
# fiocli/composectl run inside the fioserver image). Compose v2 + buildx come with it.
curl -fsSL https://get.docker.com | sh
sudo usermod -aG docker "$USER"          # re-login (or `newgrp docker`) after

# ostree is used by release-os.sh to read the built OS commit; jq parses Target metadata.
sudo apt-get install -y ostree jq tmux   # tmux: run the long OS build detached
```

> Keep this isolated from any other Qualcomm toolchain on the box — the OS build runs entirely inside
> `kas-container`, so it won't collide with a host SDK. Give it its own cache dirs (next step).

### 1.2 Persistent caches (why a dedicated box is worth it)

```bash
# On a roomy disk. These persist BETWEEN builds — that's what makes the 2nd OS
# build minutes instead of hours. No sudo needed if they're under your home.
mkdir -p ~/yocto/downloads ~/yocto/sstate
```

`build-os.sh` takes `--dl-dir` / `--sstate-dir`; `release-os.sh` forwards them if you set `DL_DIR` /
`SSTATE_DIR` in the environment. Leave them unset and the caches land inside the checkout — correct, but
easy to wipe, so point them here.

### 1.3 The fioserver image (carries fiocli **and** composectl)

The release scripts don't need `fiocli` or `composectl` on your PATH — both ship inside the update‑server
image, built from pinned source (see [docs/04](04-update-server-hosting-and-keys.md) for the key ceremony
and `update-server/Dockerfile` for what goes in). Build it once:

```bash
docker compose -f update-server/docker-compose.yml build fioserver
```

Then stand the server up and do the key ceremony — that's all [docs/04](04-update-server-hosting-and-keys.md).

### 1.4 Log the admin CLI in, once

`fio-login.sh` writes a persistent fiocli context pointing at the server's **local** control plane
(`http://localhost:8080`) — never a public name, because releases only ever run here. The context lives in
`update-server/.config/satcli.yaml` (gitignored).

```bash
# API token (recommended): mint one in the web UI (admin → API tokens).
scripts/fio-login.sh --token <API_TOKEN>
# or omit --token for the interactive OAuth2 device flow.
```

For ad‑hoc queries afterward (`devices list`, `updates tail`, manual rollouts), use `scripts/fiocli.sh` —
a thin passthrough to the in‑container `fiocli` with that same context.

### 1.5 The per‑box overlay — real server address + zero‑touch token (optional)

The committed `kas/` points the image at a **sentinel** server (`demo-server.local`) and bakes **no**
registration token — so a plain clone builds an image that can't phone home. To bake in your real server and
turn on **zero‑touch self‑enroll** (board flashes, powers on, registers itself — [docs/04 §3a](04-update-server-hosting-and-keys.md)),
drop a per‑box overlay next to the kas files:

```bash
cp kas/site.yml.example kas/site.yml      # kas/site.yml is gitignored
# edit kas/site.yml:  FIO_DEVICE_API = http://<your-DNSNAME>:8080/v1/devices
#                     FIO_DNSNAME    = <your-DNSNAME>   (same name as update-server/.env)
#                     DOORBELL_REG_TOKEN = <a device-scope token from the UI>
```

`build-os.sh` auto‑appends `kas/site.yml` to the build **after** `kas/common.yml`, so its values override the
sentinels — and because the file is gitignored, the token never enters git. Skip this file entirely and the
build still works; the image just falls back to the manual enroll in [docs/04 §3b](04-update-server-hosting-and-keys.md).
**Revoke the token once your fleet is provisioned** (docs/04) — that's what keeps a baked‑in credential safe.

---

## Part 2 — The two release lanes

Both lanes publish a **Target** on the single tag **`main`** (devices subscribe to `main`). The Foundries
model ties an **OSTree commit** *and* an **app set** into every Target; the two lanes differ only in which
half changes — the other is **carried forward** from the current newest `main` Target:

| Lane | Script | Changes | Carries forward | Device cost |
|---|---|---|---|---|
| **OS** | `release-os.sh` | the OSTree commit (new platform image) | the running apps | reboot |
| **App** | `release-app.sh` | the compose apps (new container builds) | the OSTree commit | **no reboot** |

So an OS release doesn't disturb the apps a device runs, and an app release doesn't disturb its OS. Most
day‑to‑day work — a retrained model, a dashboard tweak, a bug fix — is an **app** release.

### Lane OS — `scripts/release-os.sh`

```bash
scripts/release-os.sh                       # build, then publish an OS Target to main
scripts/release-os.sh --no-build            # publish the LAST build as-is (no rebuild)
scripts/release-os.sh --rollout all --gh-release --git-tag --yes
scripts/release-os.sh --dry-run             # print the plan, touch nothing
```

Step by step it: (1) runs `build-os.sh --kasfile kas/iq-9075-evk.yml` unless `--no-build`; (2) locates the
deploy `ostree_repo` + `*.qcomflash.tar.gz` and reads the OS commit; (3) assembles an upload dir (hardlinking
the `ostree_repo` in — instant, no extra disk); (4) reads the current `main` Target and **carries its apps
forward**; (5) `fiocli updates upload main <version> <dir>` — the server probes the hardware‑id + ostree
hash from the repo and TUF‑signs the Target. Optional tails: `--rollout`, a `gh release` with the flashable
tarball, and a git tag.

### Lane App — `scripts/release-app.sh`

```bash
scripts/release-app.sh                      # build both apps, publish an app Target to main
scripts/release-app.sh --dorbell-ref <sha>  # pin an exact dorbell commit (default: resolve main)
scripts/release-app.sh --rollout all --yes
scripts/release-app.sh --dry-run
```

It: (1) reads the **ostree hash to reuse** from the latest `main` Target — **dies if there is none**, telling
you to run `release-os.sh` first (apps need an OS to ride on); (2) resolves `dorbell`'s `main` to an exact
sha so the image is reproducible (the `doorbell` image clones the app at build time — see
[docs/02](02-app-container.md)); (3) `buildx` builds both arm64 images, pushing them to a **scratch
registry** (a `registry:2` compose sidecar on `127.0.0.1:5000`, started on demand) and exporting OCI layers;
(4) `composectl publish`+`pull` pins each image by digest and **bundles the app content into the upload dir**
— the device never touches the registry, the content ships inside the Target; (5) `fiocli updates upload
main <version> <dir> --ostree-hash <h> --hardware-id iq-9075-evk`.

> **Reproducibility.** The `dorbell` ref is pinned to a sha, and every image is pinned by `@sha256:…` digest
> in the Target — so a Target can never drift to a different image than you built, and `--dorbell-ref` lets
> you rebuild or bisect an exact commit.

---

## Part 3 — The everyday loop

```bash
# 1. work normally — commit and push is just backup/history, it ships nothing
git add apps/ && git commit -m "new recognizer model" && git push

# 2. on the box, when you decide to release:
git pull
scripts/release-app.sh --rollout front-door --yes     # app change  → no reboot
#   …or, when a Yocto layer changed:
scripts/release-os.sh  --rollout front-door --yes      # OS change   → one reboot
```

That's the entire lifecycle. [docs/05](05-ota-build-and-rollout.md) covers rollouts (canary one board, then
the rest) and watching an update land; [docs/08](08-end-to-end-runbook.md) is the whole thing as one
checklist.

---

## Part 4 — Known‑good versions, and what the first real build taught us

**You do not need any of this to build *this* repo** — every fix below is already applied in the committed
`kas/`, `meta-doorbell/`, and `update-server/` files, and a clean `scripts/release-os.sh` produces a green
build. This section is the **map for when you retarget** — a newer QLI, a different board, or an upstream
layer that moved under you. These are the exact landmines the first real IQ‑9075 build hit, in the order it
hit them.

### Known‑good versions (the triad that must agree)

| Piece | Pinned to | Where |
|---|---|---|
| QLI / `meta-qcom` | series **`wrynose`** (QLI 2.1.1), exact commits from the layer's own `ci/base.lock.yml` | `kas/iq-9075-evk.yml` |
| `kas-container` | **5.4** | `build-os.sh` (`KAS_CONTAINER_VERSION`) |
| Image recipe | **`qcom-multimedia-image`** | `kas/iq-9075-evk.yml` (`target:`) |
| Machine / HW‑id | **`iq-9075-evk`** (QCS9075, HTP v73) | `kas/iq-9075-evk.yml` |

First green build: **2026‑11‑30**, bitbake parsed 3937 recipes with 0 errors (~15,465 tasks), producing the
`*.qcomflash.tar.gz`, `*.ostreecommit.tar.xz`, and `ostree_repo/` under
`build/work/build/tmp/deploy/images/iq-9075-evk/`.

### The kas‑parse fixes (so bitbake even starts)

`kas` 5.x is strict about how repos are pinned, and QLI's layers self‑pin their siblings — so a few things
that *look* right fail:

- **Pin with `branch: wrynose`, never `refspec:` and never a `tag:`.** `refspec:` is legacy and errors the
  moment any included `ci/*.yml` uses the new‑style `branch:`. A top‑level `tag:`/`commit:` on `meta-qcom`
  collides with the branch its own includes pin → *"Both tag X and branch wrynose cannot be specified."* The
  exact commits still come from the included lock — the branch is just the handle.
- **Do not disable `meta-ai`.** `qcom-distro` has a hard `LAYERDEPENDS` on `ai`; dropping the layer aborts
  parsing. (Enabling it does *not* bloat the rootfs — nothing lands unless `IMAGE_INSTALL` asks.)
- **`meta-doorbell/conf/layer.conf` must list `wrynose` in `LAYERSERIES_COMPAT`** or your own layer is
  silently skipped and your recipes never appear.
- **The Docker engine recipe is `docker-moby`, not `docker-ce`** (which doesn't exist here →
  *"Nothing RPROVIDES 'docker-ce'"*). `common.yml` appends `docker-moby docker-compose`.
- **`lmp-auto-hostname` is vendored by `meta-doorbell`**, not provided by QLI base — that's why
  `common.yml`'s `IMAGE_INSTALL:append` for it resolves.

### The `do_rootfs` / `do_install` fixes (so the compile finishes)

These surfaced only once bitbake actually built — the kind of thing that passes parse and fails three hours
in:

- **Scarthgap `UNPACKDIR` split.** A recipe with `SRC_URI = "file://…"` must install from `${UNPACKDIR}`
  (`= ${WORKDIR}/sources`), **not** `${WORKDIR}`, or `do_install` dies with *"cannot stat"*. Fixed in
  `doorbell-polling.bb`.
- **Don't pin static GIDs.** Forcing `wayland`/`render` GIDs with `useradd-staticids` collided with the
  dynamically‑allocated `dmaheap` group and killed `weston-init`'s scriptlet in `do_rootfs`. We removed it —
  `apps/doorbell/start.sh` matches each device‑node GID (Group ID) **at runtime** ([docs/02](02-app-container.md)),
  so host GIDs needn't be stable.
- **`gtk+3-native` wrapper perms (exit 126).** The `update_gtk_icon_cache` postinstall fails with
  *"Permission denied"* because the native wrapper's `.real` binaries land mode `0644` in the sstate. Fixed in
  `meta-doorbell/recipes-gnome/gtk+/gtk+3_%.bbappend` with a `SYSROOT_PREPROCESS_FUNCS` that `chmod`s them to
  `0755` so correct perms bake into the native sstate.
- OSTree emits benign `WARNING`s that `var/lib` and `home` aren't preserved (only `/usr` is) — **expected**,
  not errors.

> **Rule of thumb when you retarget:** parse errors are almost always the kas‑ref or layer‑compat rules above;
> three‑hours‑in failures are almost always a `WORKDIR`/`UNPACKDIR` or sstate‑perms detail. Knowing which
> bucket you're in tells you where to look.

---

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `release-app.sh` dies: "no `main` Target yet" | No OS Target exists, so apps have no OS commit to ride on | Run `scripts/release-os.sh` once first |
| `composectl is not in …fioserver:local` | The image predates the composectl addition | `docker compose -f update-server/docker-compose.yml build fioserver` |
| `no fiocli context at …satcli.yaml` | Never logged in | `scripts/fio-login.sh --token <API_TOKEN>` (Part 1.4) |
| Every OS build is cold (hours) | Caches land in the wiped checkout | Set `DL_DIR` / `SSTATE_DIR` to `~/yocto/...` (Part 1.2) |
| `docker: permission denied` | User not in the `docker` group yet | `newgrp docker` (or re-login) after `usermod -aG docker` |
| arm64 app build: `exec format error` | No qemu binfmt on an x86 box | `docker run --privileged --rm tonistiigi/binfmt --install arm64` once |
| Want to check state without a release | — | `scripts/fiocli.sh devices list` / `updates list` |

## Where to go next

- Stand the server up and hold your own keys: [docs/04 · update‑server + keys](04-update-server-hosting-and-keys.md)
- What a Target is, and roll one out: [docs/05 · build & rollout](05-ota-build-and-rollout.md)
- The whole thing, blank board to field: [docs/08 · end‑to‑end runbook](08-end-to-end-runbook.md)
