# 07 · Door hardware — the physical relay (deferred)

> Status: **deferred stub.** Everything else in this tutorial — AI on the NPU, the container, the dashboard,
> the build + release lane, OTA — is complete and runnable without any door attached. This chapter is the one
> piece left for later, documented here so the seam is clean when you pick it up.

Today the app makes a **decision** (`unlock` / `deny`) and surfaces it: the on‑screen overlay (green/red), the
dashboard detection log ([docs/06](06-device-webserver.md)), and the `doorbell_sink.record_detection(...,
decision=...)` call. What it does **not** yet do is drive a physical lock. That's deliberate — a strike/relay
is the one part that varies per installation and carries real safety/electrical consequences, so it's kept out
of the demo until you're ready.

## The clean seam that's already there

The decision is already a single, named value flowing through one function. Actuating a door is one more
side‑effect at that same point — no new plumbing:

```python
# in doorbell.py, where a recognised face yields a decision today:
decision = "unlock" if score >= THRESHOLD and name != "unknown" else "deny"
doorbell_sink.record_detection(name, score, decision, thumb_bgr=face)   # already here
# door.actuate(decision)   # ← the only line this chapter will add
```

So the future `door.actuate()` reads the same `decision` the dashboard already shows. Nothing upstream changes.

## What a real build will need to decide (later)

- **Interface from the board.** A Dragonwing GPIO (General Purpose Input/Output) pin → a relay/MOSFET driver
  → the strike's own power supply. The lock is **never** powered from the board. From a container this means
  exposing the GPIO (character‑device `/dev/gpiochip*` via libgpiod) the way docs/02 already exposes the DSP
  nodes — a bind mount + privileged, or an explicit `--device`.
- **Fail‑safe vs fail‑secure.** Does the door default to locked or unlocked on power loss? This is a safety and
  sometimes a fire‑code decision, not a software one. Decide it before wiring anything.
- **Pulse, don't hold.** A strike is energised for a second or two, then released — a timed pulse, with a
  hard ceiling so a software hang can't hold it open.
- **Debounce the decision.** The recogniser already throttles repeat detections (docs/06); the actuator should
  additionally refuse to re‑fire within a cooldown, so a face lingering in frame doesn't chatter the relay.
- **OTA‑updatable like everything else.** The door logic lives in the **app container**, so it ships and
  updates through the same app lane (docs/05) — a relay‑timing change is an app‑only update, no reboot.

## Why it's safe to ship without it

The product is useful today as an **access‑log + presence** device: it recognises enrolled people, logs
everyone seen, and shows it all on the dashboard. Adding the strike later is an app update to a fleet that's
already in the field — which is exactly the property the rest of this tutorial exists to give you.

## Where to go next

- The complete sequence, blank board to field: [docs/08 · end‑to‑end runbook](08-end-to-end-runbook.md)
