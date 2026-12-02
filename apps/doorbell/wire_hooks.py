#!/usr/bin/env python3
"""wire_hooks.py — inject the doorbell-ota integration hooks into the upstream
doorbell.py at BUILD time.

The upstream dorbell app is cloned verbatim (so this repo always tracks the demo)
and knows nothing about doorbell-ota's dashboard sink or the door-relay seam.
Rather than fork the app, we apply three tiny, additive hooks to its source as a
build step (docs/06): an import, a record_enroll() at the enrollment point, and a
record_detection()+door.actuate() at the access-decision point.

It is:
  • idempotent — re-running on already-patched source is a no-op;
  • anchored — each insertion matches an exact upstream line; if an anchor is
    missing (upstream drifted), the build FAILS LOUDLY here instead of shipping a
    silently-unwired app;
  • purely additive — it never alters existing behaviour, only appends calls.

Usage:  python3 wire_hooks.py /app/doorbell.py
"""

import py_compile
import sys

# Each hook: (description, anchor-that-must-exist-once, replacement-for-that-anchor).
# The replacement reproduces the anchor verbatim and appends the hook, so applying
# it is a safe in-place expansion.
HOOKS = [
    (
        "import the sink + door modules",
        "import collections\n",
        "import collections\n"
        "import doorbell_sink  # doorbell-ota: on-device dashboard state sink\n"
        "import door           # doorbell-ota: physical door-relay seam (disabled by default)\n",
    ),
    (
        "record enrollment for the dashboard",
        '        print(f"[REG] Done — {name} added with {len(embeddings)} embeddings (TTL {app.data_ttl:.0f}s)")\n',
        '        print(f"[REG] Done — {name} added with {len(embeddings)} embeddings (TTL {app.data_ttl:.0f}s)")\n'
        '        doorbell_sink.record_enroll(name, source="qr")  # doorbell-ota\n',
    ),
    (
        "record the access decision + drive the door seam",
        (
            "                        if match:\n"
            "                            app.state = State.RECOGNIZED\n"
            "                            app.last_match = match\n"
            '                            app.status_msg = f"Welcome, {match}!"\n'
            "                        else:\n"
            "                            app.state = State.UNKNOWN\n"
            "                            app.last_match = None\n"
            '                            app.status_msg = "Unknown person — access denied"\n'
        ),
        (
            "                        if match:\n"
            "                            app.state = State.RECOGNIZED\n"
            "                            app.last_match = match\n"
            '                            app.status_msg = f"Welcome, {match}!"\n'
            '                            _decision = "unlock"\n'
            "                        else:\n"
            "                            app.state = State.UNKNOWN\n"
            "                            app.last_match = None\n"
            '                            app.status_msg = "Unknown person — access denied"\n'
            '                            _decision = "deny"\n'
            "                        # doorbell-ota: persist the decision + drive the door seam\n"
            '                        _sim = getattr(primary, "rec_sim", None) if primary else None\n'
            "                        doorbell_sink.record_detection(match, _sim, _decision)\n"
            "                        door.actuate(_decision)\n"
        ),
    ),
]

MARKER = "doorbell-ota"


def main() -> int:
    path = sys.argv[1] if len(sys.argv) > 1 else "/app/doorbell.py"
    with open(path, "r", encoding="utf-8") as f:
        src = f.read()

    if MARKER in src:
        print(f"[wire_hooks] {path} already patched; nothing to do")
        return 0

    for desc, anchor, replacement in HOOKS:
        count = src.count(anchor)
        if count != 1:
            sys.stderr.write(
                f"[wire_hooks] FATAL: anchor for '{desc}' found {count} times "
                f"(expected 1) in {path}. Upstream doorbell.py drifted — update "
                f"wire_hooks.py to match before releasing.\n"
            )
            return 2
        src = src.replace(anchor, replacement, 1)

    with open(path, "w", encoding="utf-8") as f:
        f.write(src)

    # Fail the build if our edit produced invalid Python.
    py_compile.compile(path, doraise=True)
    print(f"[wire_hooks] patched {path}: sink + door hooks wired")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
