"""doorbell_sink — record enrollments and detections for the on-device dashboard.

This is the contract between the `doorbell` app and the `doorbell-web` dashboard.
The app calls `record_enroll(...)` and `record_detection(...)`; the dashboard
reads the same SQLite file (WAL mode, so readers never block the writer).

Design rules (why this file looks paranoid):
  • A sink failure must NEVER break inference. Every public call swallows its own
    exceptions and degrades to a no-op. The doorbell keeps running even if the
    state dir is read-only, the disk is full, or SQLite is busy.
  • No hard dependency beyond the stdlib + (optional) cv2/numpy, which the app
    already has. Importing this module on a machine without them still works.
  • The schema is append-mostly: enrollments upsert by name, detections insert.

Integration (see docs/06): add three lines to doorbell.py —
    import doorbell_sink                              # top of file
    doorbell_sink.record_enroll(name, source="qr", thumb_bgr=crop)   # on enroll
    doorbell_sink.record_detection(name, score, decision, thumb_bgr=face)  # per frame decision
"""

from __future__ import annotations

import os
import sqlite3
import threading
import time
import hashlib

_LOCK = threading.Lock()
_CONN: "sqlite3.Connection | None" = None
_STATE_DIR = os.environ.get("DOORBELL_STATE_DIR", "/var/doorbell")
_DB_PATH = os.path.join(_STATE_DIR, "doorbell.sqlite")
_THUMB_DIR = os.path.join(_STATE_DIR, "thumbs")

# Throttle: don't write a detection row for the same (name, decision) more than
# once per this many seconds — a 15 FPS loop would otherwise flood the log.
_DETECTION_MIN_INTERVAL_S = 3.0
_last_detection: "dict[tuple, float]" = {}

_SCHEMA = """
CREATE TABLE IF NOT EXISTS people (
    name            TEXT PRIMARY KEY,
    source          TEXT,          -- 'qr', 'manual', ...
    thumb           TEXT,          -- filename under thumbs/, or NULL
    first_enrolled  REAL NOT NULL, -- epoch seconds
    last_enrolled   REAL NOT NULL,
    enroll_count    INTEGER NOT NULL DEFAULT 1,
    ttl_seconds     INTEGER        -- NULL = no expiry (guest TTL is per-run)
);
CREATE TABLE IF NOT EXISTS detections (
    id        INTEGER PRIMARY KEY AUTOINCREMENT,
    ts        REAL NOT NULL,       -- epoch seconds
    name      TEXT,                -- matched name, or NULL for unknown
    score     REAL,                -- similarity 0..1, or NULL
    decision  TEXT NOT NULL,       -- 'unlock' | 'deny' | 'enroll'
    thumb     TEXT                 -- filename under thumbs/, or NULL
);
CREATE INDEX IF NOT EXISTS idx_detections_ts ON detections(ts);
"""


def _connect() -> "sqlite3.Connection | None":
    """Open (once) the WAL-mode SQLite connection. Returns None on any failure."""
    global _CONN
    if _CONN is not None:
        return _CONN
    try:
        os.makedirs(_THUMB_DIR, exist_ok=True)
        conn = sqlite3.connect(_DB_PATH, timeout=5.0, check_same_thread=False)
        conn.execute("PRAGMA journal_mode=WAL;")
        conn.execute("PRAGMA synchronous=NORMAL;")
        conn.executescript(_SCHEMA)
        conn.commit()
        _CONN = conn
        return _CONN
    except Exception as exc:  # pragma: no cover - defensive
        print(f"[sink] disabled (cannot open {_DB_PATH}): {exc}", flush=True)
        return None


def _save_thumb(thumb_bgr, key: str) -> "str | None":
    """Encode a BGR frame/crop to a small JPEG under thumbs/. Returns filename."""
    if thumb_bgr is None:
        return None
    try:
        import cv2  # local import: app has it; keeps module import cheap/safe

        fname = hashlib.sha1(key.encode()).hexdigest()[:16] + ".jpg"
        path = os.path.join(_THUMB_DIR, fname)
        # Cap the long edge so the dashboard stays light.
        h, w = thumb_bgr.shape[:2]
        scale = 160.0 / max(h, w) if max(h, w) > 160 else 1.0
        if scale < 1.0:
            thumb_bgr = cv2.resize(thumb_bgr, (int(w * scale), int(h * scale)))
        cv2.imwrite(path, thumb_bgr, [cv2.IMWRITE_JPEG_QUALITY, 80])
        return fname
    except Exception:
        return None


def record_enroll(name, source="qr", thumb_bgr=None, ttl_seconds=None) -> None:
    """Record (or refresh) an enrolled person. Safe to call repeatedly."""
    if not name:
        return
    with _LOCK:
        conn = _connect()
        if conn is None:
            return
        try:
            now = time.time()
            thumb = _save_thumb(thumb_bgr, f"person:{name}")
            cur = conn.execute("SELECT enroll_count FROM people WHERE name=?", (name,))
            row = cur.fetchone()
            if row is None:
                conn.execute(
                    "INSERT INTO people(name, source, thumb, first_enrolled, "
                    "last_enrolled, enroll_count, ttl_seconds) VALUES(?,?,?,?,?,1,?)",
                    (name, source, thumb, now, now, ttl_seconds),
                )
            else:
                conn.execute(
                    "UPDATE people SET last_enrolled=?, enroll_count=enroll_count+1, "
                    "source=COALESCE(?,source), thumb=COALESCE(?,thumb), "
                    "ttl_seconds=? WHERE name=?",
                    (now, source, thumb, ttl_seconds, name),
                )
            conn.commit()
        except Exception as exc:  # pragma: no cover
            print(f"[sink] record_enroll failed: {exc}", flush=True)


def record_detection(name, score=None, decision="deny", thumb_bgr=None) -> None:
    """Record one access decision. Throttled per (name, decision) to avoid flood."""
    with _LOCK:
        conn = _connect()
        if conn is None:
            return
        now = time.time()
        key = (name or "unknown", decision)
        if now - _last_detection.get(key, 0.0) < _DETECTION_MIN_INTERVAL_S:
            return
        _last_detection[key] = now
        try:
            # Only persist a thumbnail for interesting events (not every deny of
            # the same stranger), keyed by time bucket so we don't spam the disk.
            thumb = None
            if decision in ("unlock", "enroll"):
                thumb = _save_thumb(thumb_bgr, f"det:{key}:{int(now)}")
            conn.execute(
                "INSERT INTO detections(ts, name, score, decision, thumb) VALUES(?,?,?,?,?)",
                (now, name, score, decision, thumb),
            )
            conn.commit()
        except Exception as exc:  # pragma: no cover
            print(f"[sink] record_detection failed: {exc}", flush=True)


def purge_detections(older_than_days: float = 30.0) -> None:
    """Optional housekeeping: drop detection rows older than N days."""
    with _LOCK:
        conn = _connect()
        if conn is None:
            return
        try:
            cutoff = time.time() - older_than_days * 86400
            conn.execute("DELETE FROM detections WHERE ts < ?", (cutoff,))
            conn.commit()
        except Exception:
            pass
