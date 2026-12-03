# 07 · Door hardware — the physical relay (seam ships, disabled)

> Status: **software seam ships; physical actuation is opt‑in and off by default.** Everything else in this
> tutorial — AI on the NPU, the container, the dashboard, the build + release lane, OTA — is complete and
> runnable without any door attached. The door *code* is now in the image too, but it is a **no‑op** until you
> deliberately enable it and wire real hardware, so a fielded demo never drives a lock by accident.

**Why is this the one part left switched off?** Everything else recognises a face and *decides* to unlock — but
actually driving an electric lock touches mains‑adjacent wiring, fire code, and real safety liability, and it's
the one piece that differs for every physical installation. So the software is in place and ships with every
update, but it stays a **no‑op** until you deliberately enable it and wire hardware. That way a demo in the
field can never fire a lock by accident, and turning it on later is just a config change to devices already
deployed — not a re‑flash.

Today the app makes a **decision** (`unlock` / `deny`) and surfaces it: the on‑screen overlay (green/red), the
dashboard detection log ([docs/06](06-device-webserver.md)), and the `doorbell_sink.record_detection(...)`
call. Alongside that same decision it now calls `door.actuate(decision)` — which, unconfigured, **does
nothing**. Driving a real strike/relay is the one part that varies per installation and carries real
safety/electrical consequences, so it stays inert until you opt in.

## The seam that's already wired

The decision is a single, named value flowing through one point, and [`apps/doorbell/wire_hooks.py`](../apps/doorbell/wire_hooks.py)
already injects the actuation call there at build time ([docs/02](02-app-container.md)):

```python
# in doorbell.py, at the access decision (injected by wire_hooks.py):
doorbell_sink.record_detection(match, _sim, _decision)   # dashboard log
door.actuate(_decision)                                  # pulses ONLY on "unlock", and only if enabled
```

[`apps/doorbell/door.py`](../apps/doorbell/door.py) is that seam. By design it is **fail‑secure and silent
unless fully configured** — `actuate()` returns immediately (no‑op) unless **all** of these hold: `DOORBELL_DOOR_ENABLE`
is set, `DOORBELL_DOOR_LINE` names a GPIO line, and `libgpiod` is importable in the container. So the code
ships in every image but a plain demo never energises anything.

## Enabling it (when you have hardware)

`door.py` is driven entirely by environment variables — add them to the inference service in
[`apps/doorbell/docker-compose.yml`](../apps/doorbell/docker-compose.yml) and ship it as an ordinary app‑only
update (docs/05):

| Env var | Default | Meaning |
|---|---|---|
| `DOORBELL_DOOR_ENABLE` | *(unset)* | Master switch. Unset ⇒ `actuate()` is a no‑op. |
| `DOORBELL_DOOR_LINE` | *(unset)* | GPIO line offset (or name) driving the relay. Required to arm. |
| `DOORBELL_DOOR_CHIP` | `gpiochip0` | Which `/dev/gpiochip*` the line is on. |
| `DOORBELL_DOOR_ACTIVE_LOW` | *(unset)* | Set if the relay board is active‑low. |
| `DOORBELL_DOOR_PULSE_S` | `2.0` | Unlock pulse length, seconds (hard‑capped at 10). |
| `DOORBELL_DOOR_COOLDOWN_S` | `5.0` | Minimum gap between pulses, so a lingering face can't chatter the relay. |

The design decisions `door.py` already encodes — so you don't have to rediscover them:

- **Interface from the board.** A Dragonwing GPIO (General Purpose Input/Output) pin → a relay/MOSFET driver
  → the strike's own power supply. The lock is **never** powered from the board. From the container this means
  exposing the GPIO character device (`/dev/gpiochip*` via libgpiod) — the `privileged` inference container
  (docs/02) already has it; a locked‑down deployment would bind‑mount the specific chip instead.
- **Fail‑secure, resting de‑energised.** The line sits inactive; `actuate("unlock")` *pulses* it. A strike that
  must stay powered‑to‑lock (fail‑safe) is a wiring/fire‑code choice you make with `DOORBELL_DOOR_ACTIVE_LOW`
  and the relay board — decide it before wiring anything.
- **Pulse, don't hold.** Energised for `DOORBELL_DOOR_PULSE_S` by a background daemon thread, then released —
  with a hard ceiling so a software hang can't hold the door open.
- **Debounce the decision.** The recogniser already throttles repeat detections (docs/06); `door.py`
  *additionally* refuses to re‑fire within `DOORBELL_DOOR_COOLDOWN_S`.
- **Exception‑swallowing.** Like the sink, any GPIO error is caught and logged — a wiring fault never takes
  inference down. Supports both libgpiod v2 (`request_lines`) and v1 (`chip.get_line`).
- **OTA‑updatable like everything else.** The door logic lives in the **app container**, so enabling it or
  changing relay timing is an app‑only update (docs/05) — no reboot.

## Why it's safe to ship (disabled)

The product is useful today as an **access‑log + presence** device: it recognises enrolled people, logs
everyone seen, and shows it all on the dashboard. The door seam is present but inert, so turning on a physical
lock is a config change to a fleet that's already in the field — exactly the property the rest of this tutorial
exists to give you.

## Where to go next

- The complete sequence, blank board to field: [docs/08 · end‑to‑end runbook](08-end-to-end-runbook.md)
