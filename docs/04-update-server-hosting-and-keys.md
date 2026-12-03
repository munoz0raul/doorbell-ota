# 04 · The update‑server — self‑hosted OTA, and the keys you hold

> Goal: stand up **your own** Foundries update‑server, perform the **key ceremony** that makes you the trust
> anchor for every update, and **enroll** your first board. After this, [docs/05](05-ota-build-and-rollout.md)
> signs and ships Targets to it. Prereqs: [docs/00](00-architecture.md) (actor #3); Docker + Docker Compose on
> a Linux host that the boards can reach on the LAN.

> **Why must I run a server and "hold keys"?** Over‑the‑air updates cut both ways: the same channel that lets
> *you* improve a device in the field would let an *attacker* push malware to it — unless every update is
> cryptographically signed and every device refuses anything not signed by you. This chapter stands up the
> server that does that signing and issues each device its own identity. "Holding the keys" sounds heavy, but
> in practice it's one directory of secrets you generate once and back up. The trade‑off is explicit and worth
> understanding: self‑hosting means nothing about your fleet or firmware leaves your infrastructure — but those
> keys are now **yours** to protect. Lose them and you can't update your fleet; leak them and someone else can.
> **The one step you must not skip is backing that directory up.**

A hosted FoundriesFactory does three jobs you are about to do yourself:

1. **Sign** every update with **TUF** (The Update Framework) keys, so a device can prove an update is really
   from you and hasn't been tampered with.
2. **Mint** a unique **mTLS** (mutual‑TLS) client identity for each device, so the server only ever talks to
   devices it enrolled — and devices only ever talk to the real server.
3. **Serve** the Targets (OSTree commits + compose apps) over an authenticated gateway, and let you roll them
   out to specific devices.

The open‑source [`foundriesio/update-server`](https://github.com/foundriesio/update-server) is exactly that,
as a single Go binary (`fioserver`) backed by SQLite. Self‑hosting it means **you hold the keys** — nothing
about your fleet or your firmware leaves your infrastructure. The price is that the key material is now
**yours to protect**: lose the datadir and you can't update your fleet; leak it and someone else can.

```
      you (workstation)                        the device (board)
            │                                        │
   fiocli / web UI :8080                    aktualizr-lite, mTLS
   upload Targets, roll out                 polls every ~5 s
            │                                        │
            ▼                                        ▼
  ┌──────────────────────── fioserver (your host) ────────────────────────┐
  │  :8080  web UI + REST API (/v1)      :8443  device gateway (mutual-TLS) │
  │                                                                        │
  │  datadir/  ◀── the crown jewels ──▶  TUF keys  +  mTLS PKI root        │
  │            (signs Targets)           (mints each device's client cert) │
  └────────────────────────────────────────────────────────────────────────┘
```

Everything in this chapter lives under [`update-server/`](../update-server/). The committed hostname is the
sentinel `demo-server.local`; your real host/IP goes in `update-server/.env` (gitignored) and into the cert at
init — **never into a committed file.**

---

## Part 1 — Decide the name and ports *first* (they get burned in)

Two things get baked in at init and can't be changed without re‑initializing and re‑enrolling every device:

- **The DNS name (or IP)** the devices use to reach you. It goes into the server's TLS certificate. Devices
  must be able to resolve/reach it. Use a LAN name (`doorbell-ota.lan`), or set `SERVER_IP` so devices connect
  with no DNS at all.
- **The device‑gateway port (`:8443`).** It's embedded into every device's `sota.toml` at enrollment. Pick it
  before you enroll anything.

```bash
cd update-server
cp .env.example .env
# edit .env:  DNSNAME=doorbell-ota.lan   (and/or SERVER_IP=10.0.0.5)
```

> The web UI/API is `:8080`, the device gateway is `:8443`. Keep `:8080` on your LAN or behind a reverse
> proxy — it's your admin surface. `:8443` is the only port devices ever use.

---

## Part 2 — The key ceremony (run once)

```bash
cd update-server
./devserver-init.sh          # reads .env for DNSNAME / SERVER_IP
```

`devserver-init.sh` builds the `fioserver` image (from source, pinned ref) and runs `fioserver devserver-init`
as a one‑shot container writing into the persistent `datadir` volume. Under the hood it is:

```
fioserver --datadir=/var/local/datadir devserver-init \
    --dnsname <your-name> [--ip <your-ip>] [--admin-password <pw>]
```

> **Version note (from the first real build).** Current `fioserver` `devserver-init` takes **only**
> `--dnsname` / `--ip` / `--admin-password`. Older trees also had `--tlsexpirydays` / `--caexpirydays`; upstream
> **removed** them, so don't pass them. `devserver-init.sh` already uses the right set — this is just so you
> recognise the flags if you read an older guide.

What it creates in the datadir:

| Artifact | Role | If leaked / lost |
|---|---|---|
| **TUF root + signing keys** | Sign every Target. A device rejects anything not signed by these. | Leaked → attacker can forge updates. Lost → you can't publish updates. |
| **mTLS PKI root + device CA** | Mint each device's client cert; authenticate the gateway to devices. | Leaked → attacker can impersonate server *or* devices. Lost → can't enroll new devices. |
| **`admin:admin` user** | Web UI / API login. | **Change it immediately** in the UI (or seed your own with `ADMIN_PASSWORD` in `.env`). |

### What the `fioserver` image is built from (and the drift we pinned past)

The image is built from source ([`update-server/Dockerfile`](../update-server/Dockerfile)) so you can audit the
binary that holds your keys. Upstream moves, and the first real build had to pin past three things — all
already handled in the Dockerfile, noted here so a future rebuild makes sense:

| Pin | Why |
|---|---|
| build base `golang:1.27-bookworm` + `GOTOOLCHAIN=auto` | `update-server`'s `go.mod` now needs Go ≥ 1.27.3; a 1.22 base fails. `auto` lets Go fetch the exact toolchain the module asks for if upstream bumps again. |
| admin CLI built from `cmd/cli` (installed as `fiocli`) | upstream renamed it from `cmd/fiocli` → `cmd/cli`. The release scripts still call it `fiocli`. |
| `composectl` from `foundriesio/composeapp` + `skopeo` in the runtime | `release-app.sh` uses `composectl` to bundle app content *into* a Target (so devices never pull from a registry); `skopeo` backs its registry copies. |
| `UPDATE_SERVER_REF` pinned to commit **`0f94300`**, not `main`/a tag | The Target‑upload route must accept a multi‑hundred‑MB OS tarball. Commit `e42bf58` (Nov 2025) switched it to `DecompressWithConfig` (32 GB cap); earlier binaries use echo's small default and return **HTTP 413** at ~70 MB. Release **`v1.0-rc3` predates `e42bf58`**; `0f94300` is the `main` HEAD that includes it. `main` is also a trap because a cached Docker clone layer silently pins you to whatever it was first fetched at — so a plain `docker compose build` can hand you a stale binary. Bump this ref **deliberately**, and rebuild `--no-cache` when you do. |

Pin `UPDATE_SERVER_REF` / `COMPOSEAPP_REF` in `.env` to an exact commit for a fully reproducible server (they
default to the audited `0f94300` above, not `main`). If a large OS‑Target upload ever 413s, you are on a ref
older than `e42bf58` — rebuild the image `--no-cache` on a ref that includes it, then recreate the container
(your datadir/keys/login persist in the named volume).

### Back up the datadir — now, and after every enrollment

```bash
# names the volume doorbell-ota_datadir (compose project + volume name)
docker run --rm -v doorbell-ota_datadir:/d -v "$PWD":/b debian:bookworm-slim \
  tar czf /b/datadir-backup.tgz -C /d .
```

Store that tarball somewhere safe and **out of git** (`.gitignore` already blocks `datadir/`, `*.pem`,
`*.key`, `sota.toml`, provisioning blobs). This single directory is your entire chain of trust.

---

## Part 3 — Start it, and enroll the first board

```bash
cd update-server
docker compose up -d
docker compose logs -f fioserver     # watch it come up on :8080 and :8443
```

Open `http://<DNSNAME>:8080/`, log in `admin:admin`, **change the password**.

Now get your first board registered. Registration just means: the device generates a key + CSR, the server
**signs it** and hands back a minted client cert + `root.crt` + a ready `sota.toml` (auto‑pointed at your
gateway — `tls.server`, `uptane.repo_server`, `pacman.ostree_server`, `pacman.compose_apps_proxy` all set,
**no hand‑editing**), and the device drops those into `/var/sota` and starts polling every ~5 s
([docs/02](02-app-container.md)'s polling override set that cadence). The **`--tag`** (`main`) decides which
Targets the device is eligible for — a device only pulls Targets carrying its tag.

The server's registration endpoint (`POST /v1/devices`) has **two** ways in. Pick one.

> **The one DNS subtlety both paths handle for you.** `sota.toml` is written **IP‑based**, so the device
> reaches the gateway with no DNS at all. But the *app bundle* pins its container‑registry host as the server's
> **DNSNAME** (`demo-server.local` by default) — and on a flat LAN with no DNS/mDNS for that name, app install
> would fail with `lookup demo-server.local: no such host`. Both enrollment paths below close this gap
> automatically: after registering, they pin `DNSNAME → <server‑IP>` in the board's `/etc/hosts` (idempotent;
> `/etc` survives OSTree merges). Override the name with `FIO_DNSNAME` (build) or `--dns-name` (manual) if your
> server's cert uses a different one.

### 3a — Zero‑touch self‑enroll (recommended for a product)

This is the "flash it, power it on, it appears in your fleet — no human touches it" path. It's how a real
product provisions in the field, and it's the update‑server's **native** model: `POST /v1/devices`
authorized by a **registration token** registers a device directly, with no approval step.

You already turned this on at build time if you filled in `kas/site.yml` ([docs/03](03-build-and-release.md)).
The three moving parts:

1. **Mint a registration token.** In the UI (`http://<DNSNAME>:8080/`) → admin → **API tokens**, create a
   token scoped to **device creation** (not your full admin token). Copy it once — you can't read it again.
2. **Bake it into the image.** On the build box, `cp kas/site.yml.example kas/site.yml` and set your real
   `FIO_DEVICE_API` (`http://<DNSNAME>:8080/v1/devices`), `FIO_DNSNAME` (the **same** `<DNSNAME>` you set in
   `update-server/.env` — this is what first‑boot pins in `/etc/hosts`, see the DNS note above), and
   `DOORBELL_REG_TOKEN = "<the token>"`. `kas/site.yml` is **gitignored** — the token never enters git.
   Rebuild and flash ([docs/08](08-end-to-end-runbook.md)).
3. **Power the board on.** The `doorbell-auto-register` first‑boot service (in `meta-doorbell`) sees there's
   no `/var/sota/sota.toml`, reads the baked token, calls `fio-device-register --api-token …`, and the device
   is enrolled before `aktualizr-lite` even starts. It then removes the token file from the running system and
   never fires again. Watch it land:

   ```bash
   scripts/fiocli.sh devices list          # the board shows up on its own
   ```

> **The credential, and how to keep it safe.** `DOORBELL_REG_TOKEN` is a **shared** secret baked into the
> image — the deliberate trade for zero‑touch. Two rules make that safe, and the tutorial treats them as part
> of the procedure, not an afterthought:
> - **Scope it narrow.** A device‑creation token can enroll devices and nothing else. Never bake your admin
>   token.
> - **Revoke it when you're done provisioning**, or rotate it per production batch. After revocation the baked
>   token is dead weight — already‑enrolled devices keep their own minted mTLS certs and are unaffected. This
>   is the single most important habit: a leaked image with a **revoked** token can register nothing.
>
> **Where revoke lives (this build).** Revocation is a **web‑UI action** (`http://<DNSNAME>:8080/` → admin →
> API tokens → revoke). The pinned `fioserver`/`fiocli` here expose **no token‑revoke subcommand** — `fiocli`
> covers `configs / devices / updates / pki / login` only, and tokens are stored hashed, not in plaintext — so
> there is no scripted CLI revoke to reach for. Mint the token in the UI (3a) and revoke it in the UI. Until
> you do, keep it only in the gitignored `kas/site.yml`; the first‑boot service already drops the baked
> `auto-register.env` from each device after it enrolls, so the token isn't left at rest on the board.

### 3b — Manual enroll (one board, or no token baked)

If you didn't bake a token (a plain build of this repo, or you just want to bring up one board by hand), the
image falls back to the interactive flow. The helper isn't in the OS image — copy it to the board first, then
run it there:

```bash
# from the build box, copy the one script over (it's the only repo file the board needs):
scp scripts/fio-enroll.sh root@<board>:/tmp/

# on the board (no server host is hard-coded in git — you pass it):
/tmp/fio-enroll.sh --server http://doorbell-ota.lan:8080 --name front-door --tag main
```

(The script is a thin wrapper around `fio-device-register`, which **is** in the QLI image — if you prefer, call
that directly with the same `--device-api`/`--oauth-api`/`--name`/`--tag` args and skip the copy.)

It prints a **user code**; approve it once:

- **Web:** `http://<DNSNAME>:8080/` → Devices → approve, **or**
- **CLI** on the box (Part 4): `scripts/fiocli.sh devices approve <user-code>`

Same end state as 3a — a minted cert + `sota.toml` in `/var/sota` — just with a human in the loop. Enroll each
additional IQ‑9075 the same way with its own `--name`.

---

## Part 4 — `fiocli`, on the box, over localhost

`fiocli` is how you drive the server from a script. It is **not** on the host PATH — it's built into the
`fioserver` image (alongside `composectl`; see `update-server/Dockerfile`). Because every release runs **on
this same box**, `fiocli` talks to the server over `http://localhost:8080` — so no public host or credential
for it ever lands in git. Two wrappers hide the `docker run` plumbing:

```bash
scripts/fio-login.sh --token <API_TOKEN>    # once: writes the admin context (gitignored)
scripts/fiocli.sh devices list              # see enrolled + pending
scripts/fiocli.sh devices approve <user-code>   # approve an enrollment
```

`fio-login.sh` persists the context under `update-server/.config/satcli.yaml`. The release scripts in
docs/05 call the same in‑container `fiocli` internally for `updates upload` and `create-rollout`;
`scripts/fiocli.sh` is the handle for everything they don't wrap. (Mint the API token in the web UI under
admin → API tokens, or omit `--token` for the interactive device flow.)

---

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `devserver-init` refuses to run | datadir already initialized | It won't clobber keys. To start clean, remove the `datadir` volume (destroys your trust anchor) |
| Device: `certificate signed by unknown authority` | DNSNAME/IP changed after init, or device can't reach the gateway name | The cert's name must match what the device dials; re‑init + re‑enroll if you changed it |
| Device enrolls but never pulls | Gateway `:8443` unreachable, or wrong port baked into `sota.toml` | Confirm `:8443` is open from the board; the port must have been set before enrollment |
| `fiocli` 401 / forbidden | Not logged in, or token lacks scope | `scripts/fio-login.sh --token <API_TOKEN>` again; the admin user holds the needed scopes |
| Web UI assets missing/broken | git‑lfs content not pulled when building the image | The Dockerfile runs `git lfs pull`; rebuild with `docker compose build --no-cache fioserver` |
| Device shows pending forever | User code never approved (manual flow, 3b) | Approve via UI or `scripts/fiocli.sh devices approve <code>` |
| Zero‑touch board never registers | No real token baked (sentinel), or `FIO_DEVICE_API` unreachable from the board | `journalctl -u doorbell-auto-register` on the board; confirm `kas/site.yml` had a real token + server at build; confirm the board can reach `:8080` |
| Zero‑touch: `401/403` in the auto‑register log | Token revoked, wrong, or lacks device‑create scope | Mint a fresh device‑scope token (3a), rebuild/reflash, or enroll that board manually (3b) |
| App install fails: `lookup demo-server.local: no such host` | The registry DNSNAME doesn't resolve on the board's LAN and the `/etc/hosts` alias wasn't written | Normally both enroll paths add it automatically; if you enrolled another way, add `<server-IP> <DNSNAME>` to the board's `/etc/hosts`, or set `FIO_DNSNAME`/`--dns-name` to match your cert |

## Where to go next

- Keys are live and a device is enrolled — now **make and ship an update**:
  [docs/05 · OTA build & rollout](05-ota-build-and-rollout.md)
- Need the full first‑boot‑to‑field sequence? → [docs/08 · end‑to‑end runbook](08-end-to-end-runbook.md)
