#!/bin/bash
# Doorbell OTA entrypoint. Runs as root inside a privileged container, then drops
# to the Weston UID to draw on screen. Does four things the static compose cannot:
#   1. Find the board DSP cdsp dir and symlink it to /usr/lib/dsp/cdsp (the path
#      the in-container FastRPC lib probes for the shell + QNN skel). Needs root.
#   2. Set DOORBELL_SOC_TAG=qcs9075 so doorbell.py loads the IQ-9075 (HTP v73)
#      context binary. This is an IQ-9075-only product; it warns if the board's
#      HTP skel isn't v73.
#   3. Prepare the shared product-state dir (/var/doorbell) so the dashboard can
#      read the roster + detection log the app writes.
#   4. Drop to the Weston UID (gosu) so Weston's UID-based XWayland auth lets the
#      OpenCV window draw. Falls back to Xvfb (view appears nowhere) if no Weston.
set -euo pipefail

# --- 1 + 2: DSP skel detection + /usr/lib/dsp/cdsp symlink + SoC tag ----------
# IQ-9075-only product: the context binary is always the HTP v73 (qcs9075) pair.
DSP_CDSP_DIR=""
DOORBELL_SOC_TAG=qcs9075
for d in $(find /usr/share/qcom -type d -path '*/dsp/cdsp' 2>/dev/null); do
    if [ -e "$d/fastrpc_shell_unsigned_3" ] && \
       ls "$d"/libQnnHtpV*Skel.so 2>/dev/null | grep -q .; then
        DSP_CDSP_DIR="$d"
        htp_skel=$(ls "$d"/libQnnHtpV*Skel.so 2>/dev/null | head -1)
        htp_ver=$(basename "$htp_skel" | sed 's/libQnnHtpV\([0-9]*\)Skel\.so/\1/')
        if [ "$htp_ver" != 73 ]; then
            echo "[doorbell] WARNING: HTP v${htp_ver} detected, but this is an IQ-9075 (v73) build." >&2
        fi
        echo "[doorbell] DSP: $DSP_CDSP_DIR (HTP v${htp_ver}, SoC=${DOORBELL_SOC_TAG})"
        break
    fi
done
if [ -n "$DSP_CDSP_DIR" ]; then
    mkdir -p /usr/lib/dsp
    ln -sfn "$DSP_CDSP_DIR" /usr/lib/dsp/cdsp
else
    echo "[doorbell] WARNING: no board DSP cdsp dir found; NPU falls back to CPU" >&2
fi
export DOORBELL_SOC_TAG

# --- 3: shared product-state dir ---------------------------------------------
# The app records enrollments + detections here; the doorbell-web dashboard reads
# them. World-writable so the dropped (non-root) UID can write the SQLite + thumbs.
export DOORBELL_STATE_DIR=${DOORBELL_STATE_DIR:-/var/doorbell}
mkdir -p "$DOORBELL_STATE_DIR"/thumbs
chmod -R a+rwX "$DOORBELL_STATE_DIR" 2>/dev/null || true

# --- Common env ---------------------------------------------------------------
export HOME=/app
export XDG_CONFIG_HOME=/tmp
export XDG_CACHE_HOME=/tmp
export PYTHONUNBUFFERED=1

# --- 4: display — Weston XWayland, or Xvfb fallback ---------------------------
if [ -S /tmp/.X11-unix/X0 ]; then
    WESTON_UID=$(stat -c %u /tmp/.X11-unix/X0 2>/dev/null || echo 1000)
    echo "[doorbell] Weston XWayland (socket uid=${WESTON_UID}); DISPLAY=:0"
    chmod -R a+rX /app 2>/dev/null || true
    chmod -R a+rwX /app/.insightface 2>/dev/null || true

    # Device access for the dropped UID. Dropping from root loses blanket device
    # access; the HTP session opens /dev/fastrpc-cdsp + /dev/dma_heap/system and
    # the camera opens /dev/video*. In a privileged container these carry their
    # HOST gids, so add the target user to a group matching each node's gid.
    target_user=$(getent passwd "${WESTON_UID}" | cut -d: -f1 || true)
    if [ -z "${target_user}" ]; then
        target_user=doorbell
        useradd -u "${WESTON_UID}" -M -s /usr/sbin/nologin "${target_user}" 2>/dev/null || true
    fi
    for node in /dev/fastrpc-cdsp /dev/dma_heap/system $(ls /dev/video* 2>/dev/null); do
        [ -e "${node}" ] || continue
        gid=$(stat -c %g "${node}" 2>/dev/null) || continue
        [ "${gid}" = 0 ] && continue
        gname=$(getent group "${gid}" | cut -d: -f1 || true)
        if [ -z "${gname}" ]; then
            gname="dev_${gid}"
            groupadd -g "${gid}" "${gname}" 2>/dev/null || true
        fi
        usermod -aG "${gname}" "${target_user}" 2>/dev/null || true
    done
    echo "[doorbell] ${target_user} groups: $(id -Gn "${target_user}" 2>/dev/null || true)"

    export DISPLAY=:0
    export XDG_RUNTIME_DIR=/run/user/${WESTON_UID}
    echo "[doorbell] starting backend=npu as uid=${WESTON_UID} ..."
    exec gosu "${WESTON_UID}" env HOME=/app DOORBELL_STATE_DIR="$DOORBELL_STATE_DIR" \
        python3 /app/doorbell.py --backend npu
else
    echo "[doorbell] no Weston socket; using Xvfb (view appears nowhere)"
    Xvfb :1 -screen 0 1280x720x24 -nolisten tcp &
    export DISPLAY=:1
    echo "[doorbell] starting backend=npu ..."
    exec python3 /app/doorbell.py --backend npu
fi
