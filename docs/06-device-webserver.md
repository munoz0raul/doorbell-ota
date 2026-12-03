# 06 · On‑device web dashboard

> **Goal:** a page at **`http://<board>:8070`** that shows everyone enrolled and a live log of every face the
> door has seen — reachable from a phone on the same Wi‑Fi, served entirely by the board, no cloud.
>
> **Prereqs:** the app container from [docs/02](02-app-container.md) and the OTA path from
> [docs/05](05-ota-build-and-rollout.md). You can do everything in this doc on a laptop first — the
> dashboard runs against seeded data without a board.

## Why build a dashboard at all?

Once the device is screwed to a wall in someone's home, you can't attach a monitor or open a terminal to check
on it. A product still has to answer simple questions from a distance: is it running? who has it seen? did it
let the right people in? This chapter adds a small web page the device serves *itself*, reachable from a phone
on the same network — so the owner (and you) can confirm it's working without ever touching it.

Equally important is what it deliberately **can't** do: it only ever *reads* state, never changes it, because
anything reachable on the network must never be able to unlock a door. That read‑only rule shapes every choice
below.

## Why a second container (and not a route in the app)

The `doorbell` app is a big image: Python 3.10, the QNN (Qualcomm Neural Network) runtime, OpenCV, the
InsightFace models, the per‑HTP context binaries. Bolting a web server onto it would mean every dashboard
tweak rebuilds and re‑ships that whole image, and a crash in the web thread could take inference down.

So the dashboard is its own tiny container, **`doorbell-web`** — `python:3.12-slim` + Flask, no AI runtime,
no `cv2`. The two containers never call each other. They share exactly one thing: a **state directory** on
the host, `/var/doorbell`, that the app writes and the dashboard reads **read‑only**.

```
         ┌──────────────────────┐        writes          ┌─────────────────────────┐
         │  doorbell (inference) │ ───────────────────▶   │  /var/doorbell          │
         │  host net, privileged │                        │   doorbell.sqlite (WAL) │
         └──────────────────────┘                         │   thumbs/*.jpg          │
                                                          └───────────┬─────────────┘
         ┌──────────────────────┐        reads (ro)                   │
         │  doorbell-web (:8070) │ ◀───────────────────────────────────┘
         │  Flask, slim, no cv2  │
         └──────────────────────┘
```

This is deliberate: a dashboard reachable on the LAN (Local Area Network) must not be able to mutate a
security device. The mount is `:ro`; enroll and delete stay on the physical device (the QR flow). The split
also lets the dashboard update on its own cadence in its own OTA app — a CSS change is a few‑hundred‑KB app
update, not a rebuild of the inference image.

## The contract: one SQLite file, two tables

Everything the dashboard shows comes from `/var/doorbell/doorbell.sqlite`, written by
[`apps/doorbell/doorbell_sink.py`](../apps/doorbell/doorbell_sink.py) and read by
[`apps/doorbell-web/app/server.py`](../apps/doorbell-web/app/server.py). The schema is small on purpose:

```sql
CREATE TABLE people (
    name            TEXT PRIMARY KEY,
    source          TEXT,          -- 'qr', 'manual', ...
    thumb           TEXT,          -- filename under thumbs/, or NULL
    first_enrolled  REAL NOT NULL, -- epoch seconds
    last_enrolled   REAL NOT NULL,
    enroll_count    INTEGER NOT NULL DEFAULT 1,
    ttl_seconds     INTEGER        -- NULL = no expiry
);
CREATE TABLE detections (
    id        INTEGER PRIMARY KEY AUTOINCREMENT,
    ts        REAL NOT NULL,       -- epoch seconds
    name      TEXT,                -- matched name, or NULL for unknown
    score     REAL,                -- similarity 0..1, or NULL
    decision  TEXT NOT NULL,       -- 'unlock' | 'deny' | 'enroll'
    thumb     TEXT                 -- filename under thumbs/, or NULL
);
```

Two design choices make the two‑process split safe:

- **WAL mode** (`PRAGMA journal_mode=WAL`). The writer (app) and the reader (dashboard) never block each
  other — readers see the last committed state while the writer keeps appending.
- **The dashboard opens the DB read‑only**, per request, via the SQLite URI `file:…?mode=ro`. It physically
  cannot write, so a bug or a hostile LAN client can't corrupt the app's state. If the file doesn't exist yet
  (doorbell hasn't started), every query returns `[]` and the UI shows a friendly empty state.

Thumbnails are small JPEGs under `thumbs/`, capped to a 160 px long edge, named by a SHA‑1 of their key so
re‑enrolling the same person overwrites rather than piles up.

## Wiring the app to the sink (applied automatically at build time)

The dashboard needs the app to *record* what it decides. That's what `doorbell_sink.py` is for — and it's
built to be the lowest‑risk possible change to the existing demo:

- it has **no import‑time cost** and no hard dependency beyond the stdlib (it lazy‑imports `cv2` only when
  actually saving a thumbnail);
- **every public call swallows its own exceptions** and degrades to a no‑op. If `/var/doorbell` is read‑only,
  the disk is full, or SQLite is busy, inference keeps running — the sink just stops recording.

Because the upstream app is cloned verbatim, you never hand‑edit it. [`apps/doorbell/wire_hooks.py`](../apps/doorbell/wire_hooks.py)
injects the integration at **image build time** ([docs/02](02-app-container.md)) — three anchored, idempotent
hooks into the cloned `doorbell.py`:

```python
import doorbell_sink                                   # 1) with the other imports (also imports door, docs/07)

# 2) right after the QR enrollment completes (the "[REG] Done — …" line):
doorbell_sink.record_enroll(name, source="qr")

# 3) at the access decision for a recognized (match) or unknown (None) face:
_sim = getattr(primary, "rec_sim", None) if primary else None
doorbell_sink.record_detection(match, _sim, _decision)   # _decision is "unlock" | "deny"
door.actuate(_decision)                                  # door seam — no‑op unless enabled (docs/07)
```

`record_detection` is **throttled per `(name, decision)` to once every 3 s**, so a 15 FPS (Frames Per Second)
recognition loop produces a readable log instead of thousands of identical rows. You call it every frame; the
sink decides what's worth keeping. `record_enroll` upserts by name and bumps `enroll_count`, so showing the
QR again just refreshes the entry. (The sink's richer parameters — `thumb_bgr`, `ttl_seconds` — are optional;
the wired hooks pass the minimal set, keeping the patch anchored to stable upstream lines.)

> All three files (`doorbell_sink.py`, `door.py`, `wire_hooks.py`) are **baked into the `doorbell` image**, and
> `wire_hooks.py` runs as a `RUN` step so the dashboard populates out of the box — no manual edit, nothing to
> forget. If upstream `doorbell.py` ever drifts so an anchor no longer matches, the **build fails loudly** at
> that step rather than shipping an app that silently records nothing.

## The server

[`apps/doorbell-web/app/server.py`](../apps/doorbell-web/app/server.py) is ~110 lines of Flask. Routes:

| Route | Returns |
|---|---|
| `GET /` | the dashboard shell (server‑rendered; JS then refreshes it live) |
| `GET /api/state` | JSON snapshot: `{device, now, db_present, stats, people[], detections[]}` |
| `GET /thumbs/<f>` | a thumbnail JPEG (path‑traversal guarded) |
| `GET /healthz` | `ok` — for a compose healthcheck |

`/api/state` is the whole product in one object: `stats` has `enrolled`, `seen_today`, `unlocks_today`, and
`last_event_ts`; `people[]` is the roster newest‑first; `detections[]` is the last 200 events
(`DOORBELL_LOG_LIMIT` to change). The front end ([`static/app.js`](../apps/doorbell-web/app/static/app.js))
polls it every 3 s, re‑renders the roster and the activity log, and flips a live/stale/offline status dot
based on whether the fetch succeeds. No framework, no web fonts, no external assets — the device is often
offline, so everything is self‑contained.

Configuration is all environment variables, injected by the compose app:

| Env var | Default | Meaning |
|---|---|---|
| `DOORBELL_STATE_DIR` | `/var/doorbell` | where the shared SQLite + thumbs live |
| `DOORBELL_DEVICE_NAME` | container hostname | shown in the header (the rollout can set the real name) |
| `DOORBELL_WEB_PORT` | `8070` | listen port |
| `DOORBELL_LOG_LIMIT` | `200` | max detection rows returned to the UI |

## The compose app

[`apps/doorbell-web/docker-compose.yml`](../apps/doorbell-web/docker-compose.yml) is intentionally minimal —
the opposite of the inference app's `privileged` + host‑net profile:

```yaml
services:
  doorbell-web:
    image: demo-server.local/doorbell-web:latest
    restart: unless-stopped
    ports:
      - "8070:8070"                 # bind only the dashboard port
    environment:
      DOORBELL_STATE_DIR: /var/doorbell
    volumes:
      - /var/doorbell:/var/doorbell:ro   # read-only view of the app's state
```

No privileges, no device nodes, no host networking — just the one port and a read‑only view of the shared
directory. That small surface is the point: this is the only part of the system you expose on the LAN.

## Try it on a laptop first (no board needed)

Because the dashboard only reads a SQLite file, you can run the whole thing locally against seeded data. This
is also how the UI was verified at desktop and phone widths.

```bash
cd apps/doorbell-web
python3 -m venv /tmp/dbweb && /tmp/dbweb/bin/pip install -r requirements.txt Pillow

# 1) seed a realistic state dir (5 people, a dozen events, avatar thumbnails):
/tmp/dbweb/bin/python seed_demo.py /tmp/doorbell-demo

# 2) serve it, naming the "device" so the header looks real:
DOORBELL_STATE_DIR=/tmp/doorbell-demo \
DOORBELL_DEVICE_NAME=front-door-iq9075 \
  /tmp/dbweb/bin/python app/server.py
# → open http://localhost:8070
```

`seed_demo.py` writes the exact same schema the sink uses, so what you see locally is what the board shows
once `record_*` calls start landing. Delete `/tmp/doorbell-demo` to reset.

## On the board

The dashboard ships as a second compose app in the same Target (see [docs/05](05-ota-build-and-rollout.md)).
Once the device pulls it:

1. `doorbell` starts, creates `/var/doorbell/doorbell.sqlite`, and begins recording decisions.
2. `doorbell-web` starts, finds the DB, and serves `:8070`.
3. From a phone on the same network, open `http://<board-ip>:8070`. You get the roster + a log that updates
   every 3 s as people walk up to the door.

To find the board's address without port‑scanning, read it on the device itself (`ip -4 addr` over the
console/SSH) or from your router's DHCP (Dynamic Host Configuration Protocol) lease table.

### Quick checks

```bash
curl -s http://<board-ip>:8070/healthz          # → ok
curl -s http://<board-ip>:8070/api/state | head # → JSON with stats/people/detections
```

If `/healthz` answers but `/api/state` shows `db_present: false`, the dashboard is up but the app hasn't
created the DB yet — confirm the `doorbell` container is running and that both containers mount the same
`/var/doorbell` (one `:rw` for the app, one `:ro` for the dashboard).

## What this is not (yet)

- **No remote enroll/delete.** By design — the dashboard is read‑only. Remote admin would need an
  authenticated, writable path; the hook for it (`DOORBELL_ADMIN_TOKEN`) is noted in
  [DECISIONS.md](../DECISIONS.md) but intentionally not built.
- **No historical analytics.** The log is the last `DOORBELL_LOG_LIMIT` events; `doorbell_sink.purge_detections()`
  trims rows older than 30 days so the DB stays small on a device that runs for months.
- **No TLS on `:8070`.** It's a LAN dashboard. If you expose it beyond the local network, put it behind a
  reverse proxy with TLS and auth — don't widen this container's surface.

## Next

- Haven't built the images yet? → [docs/02 · The app as a container](02-app-container.md)
- Want this shipping over the air with the inference app? → [docs/05 · Building & rolling out OTA updates](05-ota-build-and-rollout.md)
- The whole thing as one checklist → [docs/08 · End‑to‑end runbook](08-end-to-end-runbook.md)
