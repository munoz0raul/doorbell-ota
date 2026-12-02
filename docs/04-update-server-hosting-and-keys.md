# 04 · The update‑server — self‑hosted OTA, and the keys you hold

> Goal: stand up **your own** Foundries update‑server, perform the **key ceremony** that makes you the trust
> anchor for every update, and **enroll** your first board. After this, [docs/05](05-ota-build-and-rollout.md)
> signs and ships Targets to it. Prereqs: [docs/00](00-architecture.md) (actor #3); Docker + Docker Compose on
> a Linux host that the boards can reach on the LAN.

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

Pin `UPDATE_SERVER_REF` / `COMPOSEAPP_REF` in `.env` to a release tag for a fully reproducible server (they
default to `main`).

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

Now enroll a board. The QLI image from [docs/03](03-build-and-release.md) ships
`fio-device-register` (from meta‑foundries). SSH to the board and run the helper:

```bash
# on the board (no server host is hard-coded in git — you pass it):
./scripts/fio-enroll.sh --server http://doorbell-ota.lan:8080 --name front-door --tag main
```

It generates a device key + CSR, POSTs the CSR to `/v1/devices`, and writes the **minted client cert +
`root.crt` + a ready `sota.toml`** into `/var/sota`. That `sota.toml` is auto‑pointed at your gateway
(`tls.server`, `uptane.repo_server`, `pacman.ostree_server`, `pacman.compose_apps_proxy` all set) — **no
hand‑editing**. The device will poll every ~5 s once approved ([docs/02](02-app-container.md)'s polling
override set that cadence).

It prints a **user code**. Approve it once:

- **Web:** `http://<DNSNAME>:8080/` → Devices → approve, **or**
- **CLI** on the box (Part 4): `scripts/fiocli.sh devices approve <user-code>`

The **`--tag`** decides which Targets this device is eligible for — docs/05 uploads Targets under a tag
(`main`), and a device only pulls Targets matching its tag. Enroll each additional IQ‑9075 the same way with
its own `--name`.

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
| Device shows pending forever | User code never approved | Approve via UI or `scripts/fiocli.sh devices approve <code>` |

## Where to go next

- Keys are live and a device is enrolled — now **make and ship an update**:
  [docs/05 · OTA build & rollout](05-ota-build-and-rollout.md)
- Need the full first‑boot‑to‑field sequence? → [docs/08 · end‑to‑end runbook](08-end-to-end-runbook.md)
