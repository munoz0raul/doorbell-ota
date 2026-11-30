# 03 · Build & release on your own server — no CI, one box, one command

> Goal: understand the **release model** this repo uses — how a change in git becomes a signed update on the
> device — and set up the single box that does all of it. Prereqs: [docs/00](00-architecture.md) for the
> two‑lane model; [docs/02](02-app-container.md) for what the app lane builds.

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
