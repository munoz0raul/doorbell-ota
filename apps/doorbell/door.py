"""door — the physical door-strike seam for the doorbell app.

docs/07 kept the relay deferred because actuating a lock is the one part that
varies per installation and carries real electrical/safety consequences. This
module is that seam, wired but **disabled by default**: with no configuration it
is a pure no-op, so shipping it changes nothing until an installer opts in.

Enable + configure entirely through env (compose `environment:`), never code:
  DOORBELL_DOOR_ENABLE   "1"/"true" to arm the relay. Default off → no-op.
  DOORBELL_DOOR_CHIP     gpiochip name/number (default "gpiochip0").
  DOORBELL_DOOR_LINE     line offset on that chip (REQUIRED when enabled).
  DOORBELL_DOOR_ACTIVE_LOW  "1" if the relay energises on logic-low.
  DOORBELL_DOOR_PULSE_S  seconds to hold the strike open (default 2.0, capped 10).
  DOORBELL_DOOR_COOLDOWN_S  min seconds between fires (default 5.0) — debounce.

Design rules (same paranoia as doorbell_sink):
  • A door failure must NEVER break inference. Every public call swallows its own
    exceptions and degrades to a no-op.
  • Pulse, don't hold: the line is energised for PULSE_S then released, from a
    background timer, with a hard ceiling — a software hang cannot hold it open.
  • Fail-SECURE: the resting electrical state is de-energised (locked). We only
    ever pulse to unlock; we never hold the line to keep it open.
  • Debounced: a face lingering in frame cannot chatter the relay (COOLDOWN_S).

Nothing here drives the board unless DOORBELL_DOOR_ENABLE is set AND a line is
configured AND libgpiod is importable — otherwise it logs once and no-ops.
"""

from __future__ import annotations

import os
import threading
import time

_LOCK = threading.Lock()
_LAST_FIRE = 0.0
_WARNED = False
_INIT_DONE = False
_REQUEST = None  # a configured libgpiod line request, or None


def _env_bool(name: str, default: bool = False) -> bool:
    v = os.environ.get(name)
    if v is None:
        return default
    return v.strip().lower() in ("1", "true", "yes", "on")


def _env_float(name: str, default: float, lo: float, hi: float) -> float:
    try:
        return max(lo, min(hi, float(os.environ.get(name, default))))
    except Exception:
        return default


_ENABLED = _env_bool("DOORBELL_DOOR_ENABLE", False)
_CHIP = os.environ.get("DOORBELL_DOOR_CHIP", "gpiochip0")
_ACTIVE_LOW = _env_bool("DOORBELL_DOOR_ACTIVE_LOW", False)
_PULSE_S = _env_float("DOORBELL_DOOR_PULSE_S", 2.0, 0.1, 10.0)
_COOLDOWN_S = _env_float("DOORBELL_DOOR_COOLDOWN_S", 5.0, 0.0, 120.0)

try:
    _LINE = int(os.environ.get("DOORBELL_DOOR_LINE", ""))
except Exception:
    _LINE = None


def _warn_once(msg: str) -> None:
    global _WARNED
    if not _WARNED:
        print(f"[door] {msg}", flush=True)
        _WARNED = True


def _ensure_init() -> bool:
    """Lazily acquire the GPIO line the first time we actually need to fire.

    Returns True if a usable request exists. Supports both the libgpiod v2
    (gpiod.request_lines) and v1 (chip.get_line) Python APIs; if neither is
    importable the door stays a no-op.
    """
    global _INIT_DONE, _REQUEST
    if _INIT_DONE:
        return _REQUEST is not None
    _INIT_DONE = True

    if not _ENABLED:
        return False
    if _LINE is None:
        _warn_once("DOORBELL_DOOR_ENABLE set but DOORBELL_DOOR_LINE missing — staying inert")
        return False

    try:
        import gpiod  # provided by python3-libgpiod on the host/image
    except Exception as exc:
        _warn_once(f"libgpiod not importable ({exc}) — door stays inert")
        return False

    # libgpiod v2: module exposes request_lines + LineSettings.
    try:
        if hasattr(gpiod, "request_lines"):
            from gpiod.line import Direction, Value  # type: ignore
            inactive = Value.ACTIVE if _ACTIVE_LOW else Value.INACTIVE
            settings = gpiod.LineSettings(
                direction=Direction.OUTPUT,
                active_low=_ACTIVE_LOW,
                output_value=inactive,
            )
            chip = _CHIP if _CHIP.startswith("/dev/") else f"/dev/{_CHIP}"
            _REQUEST = gpiod.request_lines(
                chip, consumer="doorbell", config={_LINE: settings}
            )
            print(f"[door] armed (gpiod v2) {chip} line {_LINE} "
                  f"pulse={_PULSE_S}s cooldown={_COOLDOWN_S}s active_low={_ACTIVE_LOW}",
                  flush=True)
            return True
    except Exception as exc:
        _warn_once(f"gpiod v2 setup failed ({exc}) — door stays inert")
        return False

    # libgpiod v1: Chip + Line.request.
    try:
        chip = gpiod.Chip(_CHIP)
        line = chip.get_line(_LINE)
        line.request(consumer="doorbell", type=gpiod.LINE_REQ_DIR_OUT,
                     flags=(gpiod.LINE_REQ_FLAG_ACTIVE_LOW if _ACTIVE_LOW else 0))
        line.set_value(0)  # resting = de-energised = locked (fail-secure)
        _REQUEST = line
        print(f"[door] armed (gpiod v1) {_CHIP} line {_LINE} "
              f"pulse={_PULSE_S}s cooldown={_COOLDOWN_S}s active_low={_ACTIVE_LOW}",
              flush=True)
        return True
    except Exception as exc:
        _warn_once(f"gpiod v1 setup failed ({exc}) — door stays inert")
        return False


def _set(value: int) -> None:
    """Drive the line to logical active(1)/inactive(0), API-version agnostic."""
    req = _REQUEST
    if req is None:
        return
    try:
        if hasattr(req, "set_value"):          # v1 Line
            req.set_value(value)
        else:                                   # v2 request
            from gpiod.line import Value        # type: ignore
            req.set_value(_LINE, Value.ACTIVE if value else Value.INACTIVE)
    except Exception:
        pass


def _pulse() -> None:
    _set(1)
    try:
        time.sleep(_PULSE_S)
    finally:
        _set(0)  # always release, even if interrupted


def actuate(decision: str) -> None:
    """Called at the access-decision point. Pulses the strike on 'unlock' only.

    No-op unless the door is enabled+configured. Debounced by COOLDOWN_S and
    fired from a daemon thread so inference never blocks on the relay.
    """
    global _LAST_FIRE
    if decision != "unlock":
        return
    try:
        with _LOCK:
            if not _ensure_init():
                return
            now = time.time()
            if now - _LAST_FIRE < _COOLDOWN_S:
                return
            _LAST_FIRE = now
        threading.Thread(target=_pulse, daemon=True).start()
    except Exception as exc:  # pragma: no cover - defensive
        _warn_once(f"actuate failed: {exc}")
