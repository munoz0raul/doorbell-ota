# Decisions & open questions

This repo was scaffolded autonomously while you were away. Below are the architectural calls I made
(with reasoning so you can overrule them cheaply) and the questions whose answers would change the shape
of the tutorial. Nothing here is hard to reverse — it's a new repo and every secret is generated locally.

## Decisions I made (and why)

1. **Repo is private for now.** It carries the *tooling* for a key ceremony (TUF/PKI/device creds). No
   actual secrets are committed — they're all `.gitignore`d and generated locally — but a brand‑new repo
   touching trust material is safer born private. Flip to public with
   `gh repo edit munoz0raul/doorbell-ota --visibility public` once you've reviewed it.

2. **CI builds Yocto on *your* build server via a self‑hosted GitHub Actions runner**, not on
   GitHub‑hosted runners. A QLI image build needs the shared `sstate`/`downloads` caches and ~hours of
   CPU; GitHub's hosted runners can't carry that. This matches your "use my own build server, git‑trigger
   the build, get the artifacts back." The runner **lives on** the build server, so GitHub reaches it by
   **labels** (`self-hosted, yocto, dragonwing`) — there is no SSH and no host/IP anywhere in git. The only
   host‑specific values are the cache paths, which come from repo **Variables** (`YOCTO_DL_DIR`,
   `YOCTO_SSTATE_DIR`); the optional app‑staging step uses `UPDATE_SERVER_HOST`/`UPDATE_SERVER_USER`
   *secrets*. See [docs/03](docs/03-yocto-ci-github-actions.md).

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

## Open questions for you

1. **QLI + aktualizr‑lite, or LmP?** I built the tutorial on **QLI + aktualizr‑lite** (your proven path).
   If you intend the production device to run Foundries **LmP** instead, docs 03–05 change substantially
   (LmP has its own build/signing model). Confirm QLI is the target.

2. **Where does the update‑server live in production?** The workshop ran it on a spare board on the
   demo Wi‑Fi. For a product you'll want it on a stable host with DNS + TLS. I wrote
   [docs/04](docs/04-update-server-hosting-and-keys.md) for a **generic Linux host via Docker Compose**
   (works on a VPS, your build server, or on‑prem). Tell me the real host and I'll pin the DNS/TLS/firewall
   specifics.

3. **Public vs private repo** (see decision #1) — your call.

4. **Dashboard scope.** I built: enrolled roster + detection log with thumbnails + a live feed snapshot.
   Do you also want remote enroll/delete from the dashboard, or is it read‑only observability? (Remote
   mutation widens the attack surface on a field device; I defaulted to **read‑only + a local admin token**.)

## What's done vs. pending in this repo

- [x] Repo scaffold, README, strict `.gitignore`, this file
- [x] Docs 00–08 written
- [x] `apps/doorbell` compose app (adapted from the workshop's proven one)
- [x] `apps/doorbell-web` dashboard (runs standalone against seeded data; verified rendering)
- [x] `update-server/` compose + key‑ceremony scripts
- [x] `.github/workflows` Yocto‑on‑build‑server CI + arm64 app CI
- [ ] Wire `doorbell_sink.py` into `doorbell.py` (3‑line hook — left for your review, see docs/06)
- [ ] First real end‑to‑end run on hardware (needs the board + build server on VPN)
- [ ] Door relay/GPIO driver (deferred by you)
