"""doorbell-web — the on-device dashboard.

Read-only observability for a face-recognition doorbell in the field: who is
enrolled, and everyone the door has seen. It reads the SAME SQLite file the
`doorbell` app writes (see apps/doorbell/doorbell_sink.py), opened read-only so
it can never corrupt the app's state, and serves:

    GET /              the dashboard (server-rendered shell; JS refreshes it)
    GET /api/state     JSON snapshot {device, stats, people[], detections[]}
    GET /thumbs/<f>    a detection/enrollment thumbnail
    GET /healthz       liveness

Why read-only: a dashboard reachable on the LAN should not be able to mutate a
security device. Enroll/delete stay on the physical device (QR flow). If you
later want remote admin, gate it behind DOORBELL_ADMIN_TOKEN (see DECISIONS.md).
"""

from __future__ import annotations

import os
import socket
import sqlite3
import time

from flask import Flask, jsonify, render_template, send_from_directory, abort

STATE_DIR = os.environ.get("DOORBELL_STATE_DIR", "/var/doorbell")
DB_PATH = os.path.join(STATE_DIR, "doorbell.sqlite")
THUMB_DIR = os.path.join(STATE_DIR, "thumbs")
DEVICE_NAME = os.environ.get("DOORBELL_DEVICE_NAME") or socket.gethostname()
DETECTIONS_LIMIT = int(os.environ.get("DOORBELL_LOG_LIMIT", "200"))

app = Flask(__name__)


def _query(sql, args=()):
    """Open the app's DB read-only every request (cheap; WAL readers don't block
    the writer). Returns [] if the doorbell hasn't created the DB yet."""
    if not os.path.exists(DB_PATH):
        return []
    uri = f"file:{DB_PATH}?mode=ro"
    conn = sqlite3.connect(uri, uri=True, timeout=2.0)
    conn.row_factory = sqlite3.Row
    try:
        return [dict(r) for r in conn.execute(sql, args).fetchall()]
    except sqlite3.Error:
        return []
    finally:
        conn.close()


def _state():
    people = _query(
        "SELECT name, source, thumb, first_enrolled, last_enrolled, "
        "enroll_count, ttl_seconds FROM people ORDER BY last_enrolled DESC"
    )
    detections = _query(
        "SELECT ts, name, score, decision, thumb FROM detections "
        "ORDER BY ts DESC LIMIT ?",
        (DETECTIONS_LIMIT,),
    )
    now = time.time()
    day_ago = now - 86400
    seen_today = _query(
        "SELECT COUNT(*) AS n FROM detections WHERE ts >= ?", (day_ago,)
    )
    unlocks_today = _query(
        "SELECT COUNT(*) AS n FROM detections WHERE ts >= ? AND decision='unlock'",
        (day_ago,),
    )
    last = detections[0]["ts"] if detections else None
    return {
        "device": DEVICE_NAME,
        "now": now,
        "db_present": os.path.exists(DB_PATH),
        "stats": {
            "enrolled": len(people),
            "seen_today": seen_today[0]["n"] if seen_today else 0,
            "unlocks_today": unlocks_today[0]["n"] if unlocks_today else 0,
            "last_event_ts": last,
        },
        "people": people,
        "detections": detections,
    }


@app.route("/")
def index():
    return render_template("index.html", state=_state(), device=DEVICE_NAME)


@app.route("/api/state")
def api_state():
    return jsonify(_state())


@app.route("/thumbs/<path:fname>")
def thumbs(fname):
    if "/" in fname or ".." in fname:
        abort(404)
    if not os.path.isdir(THUMB_DIR):
        abort(404)
    return send_from_directory(THUMB_DIR, fname, max_age=3600)


@app.route("/healthz")
def healthz():
    return ("ok\n", 200, {"Content-Type": "text/plain"})


if __name__ == "__main__":
    port = int(os.environ.get("DOORBELL_WEB_PORT", "8070"))
    app.run(host="0.0.0.0", port=port, threaded=True)
