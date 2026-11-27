# 03 · Yocto on CI — your build server as a GitHub Actions runner

> Goal: **every change to the OS layers triggers a build on *your* build server, automatically, and the
> artifacts come back to GitHub.** You never SSH in to kick off `bitbake` by hand again. App changes build in
> a separate, faster lane. Prereqs: [docs/00](00-architecture.md) for the two‑lane model; [docs/02](02-app-container.md)
> for what the app lane produces.

A Yocto build is too heavy and too stateful (tens of GB of `sstate` + `downloads` caches, a `meta-qcom`
checkout, ~50 GB and hours cold) for GitHub's hosted runners. So we do what every serious Yocto shop does:
run the build on a machine **we** own, and let GitHub *orchestrate* it through a **self‑hosted runner**.

The whole trick of this chapter is keeping that machine's identity **out of git**. A self‑hosted runner is
addressed only by **labels** — GitHub sends the job to whatever box advertises them. The build server's
hostname, IP, and cache paths live in the runner's own config and in repo **Secrets/Variables**, never in a
committed file. This repo is safe to make public.

```
 git push (kas/** or meta-doorbell/**)
      │
      ▼
 GitHub Actions: yocto-os.yml
      │  "need a runner with labels [self-hosted, yocto, dragonwing]"
      ▼
 ┌─────────────────────────── your build server ───────────────────────────┐
 │  actions-runner/  ──polls GitHub──▶ picks up the job                      │
 │     └─ runs ./build-os.sh  ──▶ kas-container ▶ bitbake                    │
 │          caches:  $YOCTO_DL_DIR, $YOCTO_SSTATE_DIR  (local, fast, reused) │
 │          output:  tmp/deploy/images/<board>/{ostree_repo, *.qcomflash}    │
 └──────────────────────────────────────────────────────────────────────────┘
      │  upload-artifact
      ▼
 GitHub: os-<board>-<sha>.zip  (OSTree repo + flashable image)
      │
      ▼
 docs/05: stage it as a signed Target on the update-server
```

---

## Part 1 — Register the self‑hosted runner (one time, on the build box)

Do this **once**, on your build server. Nothing here is committed.

### 1.1 Prerequisites on the box

```bash
# Docker (kas-container runs bitbake inside a pinned container; build-os.sh needs it)
docker --version
# ~50 GB free, and a user that can run docker without sudo
sudo usermod -aG docker "$USER"   # re-login after
```

> Isolate this from any other Qualcomm toolchain on the box. The build runs entirely inside `kas-container`,
> so it won't collide with a host SDK — but give it its own cache dirs (below) so an unrelated project can't
> evict its `sstate`.

### 1.2 Create the cache directories (the reason a self-hosted runner is worth it)

```bash
# Pick a disk with room. These persist BETWEEN builds — that's what makes the
# 2nd build minutes instead of hours.
sudo mkdir -p /srv/yocto/downloads /srv/yocto/sstate
sudo chown -R "$USER" /srv/yocto
```

### 1.3 Register the runner

On GitHub: **repo → Settings → Actions → Runners → New self‑hosted runner**, Linux/ARM64 or x64 to match
your box. GitHub shows a `./config.sh` command with a **one‑time registration token**. Run it on the box, but
**add our labels**:

```bash
cd ~/actions-runner      # the dir you unpacked the runner into
./config.sh --url https://github.com/munoz0raul/doorbell-ota \
            --token <ONE_TIME_TOKEN_FROM_GITHUB> \
            --labels self-hosted,yocto,dragonwing,apps \
            --name  build-box-01 \
            --work  _work
```

- The **labels are the contract.** `yocto-os.yml` asks for `[self-hosted, yocto, dragonwing]`; `apps.yml`
  asks for `[self-hosted, apps]`. Giving one box all four labels lets it serve both lanes. Register a second,
  lighter box with just `apps` later if you want app builds off the heavy Yocto box.
- `--name` is cosmetic (shows in the Runners list). Pick anything.

Install it as a service so it survives reboots and starts on boot:

```bash
sudo ./svc.sh install
sudo ./svc.sh start
sudo ./svc.sh status     # should say "active (running)"
```

The runner now appears **Idle** under Settings → Actions → Runners, advertising its labels.

---

## Part 2 — Tell the workflows where the caches are (repo Variables)

The cache paths are build‑server‑local, so they do **not** belong in a committed file. Put them in repo
**Variables** (plaintext config, fine for paths — not secrets):

**repo → Settings → Secrets and variables → Actions → Variables → New repository variable**

| Variable | Example value | Used by |
|---|---|---|
| `YOCTO_DL_DIR` | `/srv/yocto/downloads` | `yocto-os.yml` → `build-os.sh --dl-dir` |
| `YOCTO_SSTATE_DIR` | `/srv/yocto/sstate` | `yocto-os.yml` → `build-os.sh --sstate-dir` |

If you leave them unset, `build-os.sh` falls back to caches **inside** the checkout (`build/downloads`,
`build/sstate-cache`) — correct, but wiped whenever the runner cleans the workspace, so every build is cold.
Set them.

For the app lane's optional staging step (docs/05), you'll later add **Secrets** (encrypted) — the build
server's and update‑server's addresses never appear in YAML:

| Secret | What it is |
|---|---|
| `UPDATE_SERVER_HOST` | DNS/IP of your self‑hosted update‑server (docs/04). Encrypted; set only when you wire staging. |
| `UPDATE_SERVER_USER` | SSH user for the staging push. |

> **Build‑server host/IP never enters git.** The runner knows where it is; GitHub reaches it by label. That is
> the entire point of this design.

---

## Part 3 — The two workflows

### Lane B — `yocto-os.yml` (the OS)

Triggers on **OS‑side** changes only: `kas/**`, `meta-doorbell/**`, `locks/**`, `build-os.sh`. Fires per push
to `main`, or manually via **Run workflow** (pick the board).

What it does, step by step:

1. **`runs-on: [self-hosted, yocto, dragonwing]`** → lands on your build box.
2. **checkout** this repo.
3. **`./build-os.sh --kasfile kas/<board>.yml`** with `--dl-dir`/`--sstate-dir` filled from the repo
   Variables, and `--lock locks/qli-2.1.lock.yml` if present. This is the identical command you'd run by
   hand — CI is not a special path, which is what keeps it debuggable.
4. **collect** `tmp/deploy/images/<board>/`: tar the `ostree_repo` (the OS half of a Target) and copy the
   `*.qcomflash.tar.gz` (first‑boot flashing, docs/08).
5. **upload‑artifact** `os-<board>-<sha>` — downloadable from the run page, and what docs/05 stages.

```yaml
# the shape (full file: .github/workflows/yocto-os.yml)
on:
  push: { branches: [main], paths: [ "kas/**", "meta-doorbell/**", "locks/**", "build-os.sh" ] }
  workflow_dispatch: { inputs: { board: { type: choice, options: [iq-9075-evk, iq-8275-evk] } } }
jobs:
  build:
    runs-on: [self-hosted, yocto, dragonwing]
    steps:
      - uses: actions/checkout@v4
      - run: ./build-os.sh --kasfile "kas/${BOARD}.yml" --dl-dir "$DL_DIR" --sstate-dir "$SSTATE_DIR"
      - uses: actions/upload-artifact@v4   # os-<board>-<sha>
```

`concurrency` pins it to **one build per board at a time** — two Yocto builds sharing one `sstate` will
corrupt each other.

### Lane A — `apps.yml` (the containers)

Triggers on `apps/**`. Much faster. On a self‑hosted **x86** box it builds **arm64** via `buildx` + QEMU;
on an arm64 box the QEMU step is a no‑op.

The reproducibility detail: the `doorbell` image **clones** the app from `munoz0raul/dorbell` at build time
(see [docs/02](02-app-container.md)). The workflow resolves `main` → an **exact commit sha** with
`git ls-remote` and passes it as `--build-arg DORBELL_REF=<sha>`, so the image — and the Target that wraps it
— is reproducible and auditable. Override the ref via **Run workflow** to pin or bisect.

Output is one **OCI archive** per image (`type=oci,dest=…tar`) plus an `apps-manifest.env`, uploaded as the
`apps-<sha>` artifact. OCI archives are registry‑agnostic: docs/05's `stage-app.py` loads them and pushes them
into the **update‑server's own registry** under a digest the Target pins.

**Publishing is gated, not automatic.** A plain push *builds* the images but does **not** roll anything out. To
stage a Target you run the workflow manually with `publish=true` (or run `stage-app.py` locally). This makes it
impossible for a WIP commit to reach a device.

---

## Part 4 — Run it and get the artifacts

**Automatically:** push a change under `kas/**` (OS) or `apps/**` (apps). Watch **repo → Actions**.

**Manually:** Actions → *yocto-os* → **Run workflow** → choose board → Run.

**Retrieve:** open the finished run → **Artifacts** → download `os-<board>-<sha>.zip`
(`<board>-ostree_repo.tgz` + `*.qcomflash.tar.gz`) or `apps-<sha>.zip` (the OCI tars + manifest). Hand these to
[docs/05](05-ota-build-and-rollout.md) to stage and roll out, or to [docs/08](08-end-to-end-runbook.md) to
flash a fresh board.

---

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| Job stuck **Queued**, never starts | No idle runner advertises all requested labels | `sudo ./svc.sh status` on the box; confirm labels in Settings → Runners include `yocto`+`dragonwing` (OS) or `apps` |
| Every build is cold (hours) | Cache Variables unset → caches land in the wiped workspace | Set `YOCTO_DL_DIR` / `YOCTO_SSTATE_DIR` repo Variables (Part 2) |
| `permission denied` on `/srv/yocto/...` | Runner service user can't write the caches | `chown` the cache dirs to the runner's user |
| `docker: permission denied` | Runner user not in `docker` group | `usermod -aG docker <runner-user>`, restart the service |
| OS build fails only in CI, works by hand | CI cleaned the workspace, lost an un‑pinned layer tip | Commit a lock (`locks/README.md`) so the build is reproducible |
| Two OS builds collide / `sstate` corruption | Concurrency not holding | Keep the `concurrency:` group in `yocto-os.yml`; don't register two runners both labelled `yocto` sharing one cache |
| arm64 app build: `exec format error` | QEMU binfmt not set up on an x86 box | The `setup-qemu-action` step registers it; ensure it ran before the build step |

## Where to go next

- The artifacts exist — now sign and host them: [docs/04 · update‑server + keys](04-update-server-hosting-and-keys.md)
- Then stage a Target and roll it out: [docs/05 · build & rollout](05-ota-build-and-rollout.md)
