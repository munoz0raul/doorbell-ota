#!/bin/bash
# Doorbell OTA entrypoint. Runs as root inside a privileged container, then drops
# to the Weston UID to draw on screen. Does four things the static compose cannot:
#   1. Find the board FastRPC shell and symlink its dir to /usr/lib/dsp/cdsp (the
#      hardcoded path the in-container FastRPC lib probes for the shell). Needs root.
#   2. Set DOORBELL_SOC_TAG=qcs9075 so doorbell.py loads the IQ-9075 (HTP v73)
#      context binary. This is an IQ-9075-only product.
#   3. Prepare the shared product-state dir (/var/doorbell) so the dashboard can
#      read the roster + detection log the app writes.
#   4. Drop to the Weston UID (gosu) so Weston's UID-based XWayland auth lets the
#      OpenCV window draw. Falls back to Xvfb (view appears nowhere) if no Weston.
set -euo pipefail

# --- 1 + 2: FastRPC shell detection + /usr/lib/dsp/cdsp symlink + SoC tag ------
# IQ-9075-only product: the context binary is always the HTP v73 (qcs9075) pair.
#
# What the container needs from the board is the FastRPC *shell*
# (fastrpc_shell_unsigned_3) — the stub the kernel fastrpc driver loads to spawn
# the cDSP user-PD. The QNN HTP *skel* (libQnnHtpV73Skel.so) does NOT live on the
# board: it ships inside the qai-appbuilder wheel, and qai-appbuilder points
# ADSP_LIBRARY_PATH at its own bundled copy. So this script must NOT set
# ADSP_LIBRARY_PATH — doing so overrides the wheel's correct skel path and the
# HTP fails to load (my notes: qai-appbuilder only sets its own path when the var
# is unset).
#
# BUG THIS FIXES: the old search also required a libQnnHtpV*Skel.so *beside* the
# shell. No board ships one there, so the search always failed, the symlink below
# was never created, and the in-container FastRPC lib could not find the shell
# (the /sys devicetree 'model' node it reads to derive the board DSP dir is absent
# in a container, so it only checks hardcoded paths like /usr/lib/dsp/cdsp). The
# cDSP session then never came up and HTP inference spun forever ("undefined
# m_mutex handle object"), holding the GIL and FREEZING the UI once a real camera
# fed frames. Require ONLY the shell. (Verified on IQ-9075 QLI 2.1.1: fastrpc fd
# held open, libQnnHtpV73Stub mapped, det Inference -> 9 tensors in ~3 ms.)
DSP_CDSP_DIR=""
DOORBELL_SOC_TAG=qcs9075
for d in $(find /usr/share/qcom -type d -path '*/dsp/cdsp' 2>/dev/null); do
    if [ -e "$d/fastrpc_shell_unsigned_3" ]; then
        DSP_CDSP_DIR="$d"
        echo "[doorbell] FastRPC shell: $DSP_CDSP_DIR (SoC=${DOORBELL_SOC_TAG})"
        break
    fi
done
BACKEND=npu
if [ -n "$DSP_CDSP_DIR" ]; then
    # /usr/lib/dsp/cdsp is the hardcoded path the in-container FastRPC lib probes
    # for the shell when it cannot read the board model from devicetree.
    mkdir -p /usr/lib/dsp
    ln -sfn "$DSP_CDSP_DIR" /usr/lib/dsp/cdsp
else
    # No board FastRPC shell -> the HTP cannot come up. Start on CPU so the UI
    # stays responsive instead of spinning on a dead DSP session.
    echo "[doorbell] WARNING: no board FastRPC shell under /usr/share/qcom; starting on CPU" >&2
    BACKEND=cpu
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
    echo "[doorbell] starting backend=${BACKEND} as uid=${WESTON_UID} ..."
    exec gosu "${WESTON_UID}" env HOME=/app DOORBELL_STATE_DIR="$DOORBELL_STATE_DIR" \
        python3 /app/doorbell.py --backend "$BACKEND"
else
    echo "[doorbell] no Weston socket; using Xvfb (view appears nowhere)"
    Xvfb :1 -screen 0 1280x720x24 -nolisten tcp &
    export DISPLAY=:1
    echo "[doorbell] starting backend=${BACKEND} ..."
    exec python3 /app/doorbell.py --backend "$BACKEND"
fi
