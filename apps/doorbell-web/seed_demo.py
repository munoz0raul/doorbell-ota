#!/usr/bin/env python3
"""Seed a demo doorbell.sqlite + thumbnails so the dashboard can run without a
board. Mirrors apps/doorbell/doorbell_sink.py's schema exactly.

    python3 seed_demo.py /tmp/doorbell
    DOORBELL_STATE_DIR=/tmp/doorbell python3 app/server.py   # browse :8070
"""
import os
import sqlite3
import sys
import time

STATE = sys.argv[1] if len(sys.argv) > 1 else os.environ.get("DOORBELL_STATE_DIR", "/tmp/doorbell")
THUMBS = os.path.join(STATE, "thumbs")
os.makedirs(THUMBS, exist_ok=True)
DB = os.path.join(STATE, "doorbell.sqlite")

SCHEMA = """
CREATE TABLE IF NOT EXISTS people (
  name TEXT PRIMARY KEY, source TEXT, thumb TEXT,
  first_enrolled REAL NOT NULL, last_enrolled REAL NOT NULL,
  enroll_count INTEGER NOT NULL DEFAULT 1, ttl_seconds INTEGER);
CREATE TABLE IF NOT EXISTS detections (
  id INTEGER PRIMARY KEY AUTOINCREMENT, ts REAL NOT NULL, name TEXT,
  score REAL, decision TEXT NOT NULL, thumb TEXT);
CREATE INDEX IF NOT EXISTS idx_detections_ts ON detections(ts);
"""

PALETTE = ["#6366f1", "#a78bfa", "#34d399", "#fb7185", "#fbbf24", "#38bdf8"]


def make_thumb(name, idx):
    """Draw a simple avatar JPEG (PIL if present). Returns filename or None."""
    try:
        from PIL import Image, ImageDraw, ImageFont
    except Exception:
        return None
    size = 160
    img = Image.new("RGB", (size, size), "#14141f")
    d = ImageDraw.Draw(img)
    color = PALETTE[idx % len(PALETTE)]
    d.ellipse([10, 10, size - 10, size - 10], fill=color)
    parts = name.replace(".", " ").replace("-", " ").split()
    txt = (parts[0][0] + (parts[-1][0] if len(parts) > 1 else "")).upper()
    try:
        font = ImageFont.truetype("/System/Library/Fonts/Helvetica.ttc", 66)
    except Exception:
        font = ImageFont.load_default()
    bb = d.textbbox((0, 0), txt, font=font)
    d.text(((size - (bb[2] - bb[0])) / 2, (size - (bb[3] - bb[1])) / 2 - bb[1]),
           txt, fill="white", font=font)
    fname = "seed_%d.jpg" % idx
    img.save(os.path.join(THUMBS, fname), quality=85)
    return fname


def main():
    conn = sqlite3.connect(DB)
    conn.executescript(SCHEMA)
    conn.execute("DELETE FROM people")
    conn.execute("DELETE FROM detections")
    now = time.time()

    people = [
        ("raul.munoz", "qr", 3, 5 * 3600),
        ("ana.silva", "qr", 1, 22 * 3600),
        ("kenji.watanabe", "qr", 2, 2 * 86400),
        ("maria.garcia", "qr", 1, 40 * 60),
        ("tom.okafor", "qr", 1, 6 * 86400),
    ]
    for i, (name, src, cnt, ago) in enumerate(people):
        thumb = make_thumb(name, i)
        conn.execute(
            "INSERT INTO people VALUES(?,?,?,?,?,?,?)",
            (name, src, thumb, now - ago - 600, now - ago, cnt, 120),
        )

    # A plausible recent activity stream (most recent first when the UI sorts).
    events = [
        (40,    "raul.munoz",      0.71, "unlock"),
        (95,    None,              0.22, "deny"),
        (160,   "ana.silva",       0.63, "unlock"),
        (205,   "maria.garcia",    0.58, "enroll"),
        (280,   None,              0.19, "deny"),
        (360,   "kenji.watanabe",  0.69, "unlock"),
        (520,   None,              0.31, "deny"),
        (900,   "tom.okafor",      0.66, "unlock"),
        (1500,  "raul.munoz",      0.74, "unlock"),
        (2400,  None,              0.12, "deny"),
        (3600,  "ana.silva",       0.61, "unlock"),
        (7200,  "maria.garcia",    0.57, "unlock"),
    ]
    for ago, name, score, dec in events:
        thumb = None
        if dec in ("unlock", "enroll") and name:
            idx = next((i for i, p in enumerate(people) if p[0] == name), 0)
            thumb = "seed_%d.jpg" % idx
        conn.execute(
            "INSERT INTO detections(ts, name, score, decision, thumb) VALUES(?,?,?,?,?)",
            (now - ago, name, score, dec, thumb),
        )
    conn.commit()
    conn.close()
    print("seeded %s (%d people, %d events)" % (DB, len(people), len(events)))


if __name__ == "__main__":
    main()
