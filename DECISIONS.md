# Decisions & open questions

This repo was scaffolded autonomously while you were away. Below are the architectural calls I made
(with reasoning so you can overrule them cheaply) and the questions whose answers would change the shape
of the tutorial. Nothing here is hard to reverse — it's a new repo and every secret is generated locally.

## Decisions I made (and why)

1. **Repo is private for now.** It carries the *tooling* for a key ceremony (TUF/PKI/device creds). No
   actual secrets are committed — they're all `.gitignore`d and generated locally — but a brand‑new repo
   touching trust material is safer born private. Flip to public with
   `gh repo edit munoz0raul/doorbell-ota --visibility public` once you've reviewed it.

2. **No CI. A release is a script you run on one box, by hand.** The earlier design used a self‑hosted
   GitHub Actions runner; I dropped it. `git push` is now **source control only** — it builds and ships
   nothing. A single box (build + containers + the co‑located `fioserver`) does everything, and a release is
   a deliberate run of `scripts/release-os.sh` or `scripts/release-app.sh` **on that box**. Rationale: (a) a
   QLI build needs the shared `sstate`/`downloads` caches and hours of CPU — it wants a real machine, not a
   hosted runner; (b) the box holds the TUF signing keys, so auto‑signing on every push is a liability — the
   manual run **is** the safety boundary; (c) because the scripts run *on* the server, they reach it over
   `localhost:8080`, so the server's host/IP/credentials never enter git. `fiocli` and `composectl` ship
   **inside** the fioserver image (not on the host PATH); the scripts invoke them via `docker run --network
   host`. The `.github/workflows/` directory was removed. See [docs/03](docs/03-build-and-release.md).

3. **OTA stack = Foundries `update-server` + `aktualizr-lite` on QLI**, exactly the pattern you proved in
   `electronica-voice-workshop`. I did **not** switch the device to LmP. aktualizr‑lite + OSTree ride on
   the QLI image (the `qcom-distro-sota` / `*-sota` kas config enables the SOTA client), so you keep QLI
   and still get TUF‑signed OTA. This is the single biggest fork — see open question #1.

4. **The app ships as two containers**, not one: `doorbell` (the AI app, unchanged behavior) and
   `doorbell-web` (the new dashboard). They share a small SQLite file on a host volume. Keeping the
   dashboard a separate service means it can crash/restart without touching inference, and it can be
   updated on its own cadence.

5. **The dashboard reads a SQLite DB the app writes** through a tiny sink module
   (`apps/doorbell/doorbell_sink.py`). This needs a **~3‑line integration** into `doorbell.py` (documented
   and ready to paste, in [docs/06](docs/06-device-webserver.md)). I did **not** edit the 113 KB
   `doorbell.py` blind — the hook is specified and the dashboard runs standalone against seeded data so you
   can see it before wiring it in.

6. **IQ‑9075 is the only target board for this tutorial.** The app image bakes in the IQ‑9075 (v73 /
   `qcs9075`) NPU context binaries and pins `DOORBELL_SOC_TAG=qcs9075`; `start.sh` confirms the board's
   HTP skel is v73 and warns otherwise. (The upstream demo supports other Dragonwing boards too; this
   repo is scoped to the IQ‑9075 to keep every doc and artifact unambiguous.)

7. **Door hardware is a stubbed, specified hook** ([docs/07](docs/07-door-hardware.md)) — you said you'd
   do it later. The "unlock" decision is surfaced as an event the relay driver will later consume.

8. **Zero‑touch self‑enroll via a baked, revocable registration token** (reverses an earlier manual‑only
   stance). The self‑hosted update‑server's `POST /v1/devices` natively accepts a **token‑authorized**
   registration with **no approval step** — the user‑code approval is merely the *interactive* option. So a
   production image bakes a device‑scope registration token and self‑enrolls on first boot
   (`meta-doorbell/recipes-sota/doorbell-auto-register`, [docs/04 §3a](docs/04-update-server-hosting-and-keys.md)).
   The token stays out of git: `kas/common.yml` ships a **sentinel**, and the real token + server address are
   injected at build time by the gitignored `kas/site.yml` overlay (`kas/site.yml.example` is the template).
   The security trade (a shared credential in the image) is bounded by **narrow scope + revoke‑after‑provision**,
   documented as part of the procedure. Manual `fio-enroll.sh` remains the fallback for a build with no token
   baked ([docs/04 §3b](docs/04-update-server-hosting-and-keys.md)).

## Open questions for you

1. ~~**QLI + aktualizr‑lite, or LmP?**~~ **Resolved: QLI + aktualizr‑lite** (QLI 2.1.1, `meta-qcom` series
   `wrynose`, SOTA client on the QLI image). This is the proven path and the only one the docs target.

2. ~~**Where does the update‑server live in production?**~~ **Resolved: the one build/release box.** The
   server runs co‑located with the build on a single Linux host via Docker Compose
   ([docs/04](docs/04-update-server-hosting-and-keys.md)); releases reach it over localhost. Its
   device‑facing `DNSNAME`/`SERVER_IP` (what the board connects to) is set once in the on‑box `.env`
   (gitignored) and never committed. For a hardened production deployment you'd still want DNS + TLS + a
   firewall in front of `:8443`.

3. **Public vs private repo** (see decision #1) — your call. Still private as of this writing.

4. **Dashboard scope.** I built: enrolled roster + detection log with thumbnails + a live feed snapshot.
   Do you also want remote enroll/delete from the dashboard, or is it read‑only observability? (Remote
   mutation widens the attack surface on a field device; I defaulted to **read‑only + a local admin token**.)

## What's done vs. pending in this repo

**Done**

- [x] Repo scaffold, README, strict `.gitignore`, this file
- [x] Docs 00–08 written, reconciled to the release‑script model, and (docs 03/04) annotated with the
      proven QLI 2.1.1 known‑good versions + the exact fixes the first real build needed
- [x] `apps/doorbell` compose app (adapted from the workshop's proven one)
- [x] `apps/doorbell-web` dashboard (runs standalone against seeded data; verified rendering)
- [x] `update-server/` compose + key‑ceremony scripts; image carries `fioserver` + `fiocli` + `composectl`,
      pinned past upstream drift (Go 1.27 / `cmd/cli` / removed init flags)
- [x] Release lane: `scripts/release-os.sh`, `release-app.sh`, `fio-login.sh`, `fiocli.sh`, `lib-release.sh`
      (replaced the GitHub Actions workflows, which were removed)
- [x] One build+release box provisioned (docker / ostree / tmux, shared `~/yocto` caches)
- [x] `fioserver` running on the box with the key ceremony done
- [x] First green QLI 2.1.1 OS build on the box (`ostree_repo/` + `*.qcomflash.tar.gz`, commit `f2a8f6f9…`)

**Roadmap to conclude the tutorial** (each item is a thing a reader must be able to reproduce)

1. [ ] **Validate the release lane on the box** — `release-os.sh --dry-run`, then a real OS Target, then
       `release-app.sh` for the apps. Proves docs 03 + 05 end to end on the server side. *(next up — this is
       the "test" step.)*
2. [ ] **Flash a board + self‑enroll (zero‑touch)** — bake a device‑scope token into `kas/site.yml`, flash
       the `*.qcomflash.tar.gz`, power on, and watch the board appear in the update‑server with **no human
       step** (`doorbell-auto-register` first‑boot service). Manual `fio-enroll.sh` is the fallback. Proves
       docs 04 Part 3 + docs 08 Phase B.
3. [ ] **Change the Yocto build → watch the OS update land** — a visible OS change, `release-os.sh --rollout`,
       device reboots into it. Proves docs 05 Part 2.
4. [ ] **Change a Docker app → watch the app update land (no reboot)** — bump a visible string / model,
       `release-app.sh --rollout`, containers swap in seconds. Proves docs 05 Part 1 — the payoff.
5. [ ] **Wire `doorbell_sink.py` into `doorbell.py`** (3‑line hook — left for your review, see docs/06).
6. [ ] **Door relay / GPIO driver** (deferred by you — docs/07).
