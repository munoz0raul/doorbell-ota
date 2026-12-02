# Doorbell — the AI app as an OTA compose app.
#
# Build context: this apps/doorbell/ directory. The app source (doorbell.py,
# qnn_context/, requirements.txt) is CLONED from the public dorbell repo at build
# time so this repo stays thin and always tracks the demo. This is an IQ-9075-only
# product: the HTP v73 (qcs9075) context binary is what runs; start.sh pins
# DOORBELL_SOC_TAG=qcs9075.
#
# Two hard constraints inherited from the upstream container (full rationale in
# dorbell's container/Dockerfile and in docs/02 here):
#   • ubuntu:24.04     — GLIBC 2.39, required by the host libcdsprpc.so forwarded
#                        from QLI (22.04's 2.35 fails: err 4000 → silent CPU).
#   • python3.10 venv + qai-appbuilder 2.50.0 cp310 wheel — the bundled QNN must
#                        match the board DSP firmware's QAIRT (2.50) or the HTP
#                        session is rejected (status=0x72) and falls back to CPU.
#
# The CPU InsightFace buffalo_sc ONNX models are NOT baked in (too large, and
# IQ-9075 has no internet to auto-download). Pre-stage once and mount via the
# compose volume. NPU inference does not need them.

FROM ubuntu:24.04
ARG DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
      software-properties-common ca-certificates git && \
    add-apt-repository -y ppa:deadsnakes/ppa && \
    apt-get update && apt-get install -y --no-install-recommends \
      python3.10 python3.10-venv python3.10-dev \
      libgl1 libglib2.0-0 libsm6 libxext6 libxrender1 \
      libatomic1 libyaml-0-2 v4l-utils && \
    rm -rf /var/lib/apt/lists/*

RUN python3.10 -m venv /opt/venv
ENV PATH=/opt/venv/bin:$PATH

# Clone the app. Pin DORBELL_REF=<sha> to reproduce a known-good build; `main`
# tracks the demo's latest. CI passes the resolved sha so a Target is reproducible.
ARG DORBELL_REPO=https://github.com/munoz0raul/dorbell
ARG DORBELL_REF=main
RUN git clone "$DORBELL_REPO" /tmp/dorbell && \
    git -C /tmp/dorbell checkout "$DORBELL_REF" && \
    pip install --no-cache-dir --upgrade pip && \
    pip install --no-cache-dir -r /tmp/dorbell/container/requirements.txt

# qai-appbuilder 2.50.0 (QAIRT 2.50 match). PyPI dropped 2.50.x; the only public
# cp310 build is the GitHub release. Override via --build-arg to track a board on
# a different firmware (e.g. a 2.51 wheel for 2.51 firmware).
ARG QAI_APPBUILDER_WHEEL=https://github.com/qualcomm/qai-appbuilder/releases/download/v2.50.0/qai_appbuilder-2.50.0-cp310-cp310-linux_aarch64.whl
RUN pip install --no-cache-dir "$QAI_APPBUILDER_WHEEL"

WORKDIR /app

# Bake in the app + the IQ-9075 (v73/qcs9075) context binaries. qnn_context/ is
# copied wholesale from upstream; only the qcs9075 pair is loaded at runtime.
RUN cp /tmp/dorbell/doorbell.py /app/ && \
    cp -r /tmp/dorbell/qnn_context /app/ && \
    rm -rf /tmp/dorbell

# ── Product integration: dashboard sink + door-relay seam (doorbell-ota) ──────
# doorbell_sink.py records enrollments + detections to the shared SQLite the
# dashboard reads; door.py is the physical door-relay seam (disabled by default,
# env-armed per docs/07). Both are import-safe. wire_hooks.py injects the tiny
# additive hooks into the cloned upstream doorbell.py at build time (an import, a
# record_enroll at the enroll point, and record_detection + door.actuate at the
# access-decision point) — so the upstream app stays unforked and the hook is the
# only change. It is idempotent and fails the build loudly if upstream drifts.
COPY doorbell_sink.py /app/doorbell_sink.py
COPY door.py /app/door.py
COPY wire_hooks.py /app/wire_hooks.py
RUN python3 /app/wire_hooks.py /app/doorbell.py

# xvfb: virtual framebuffer so cv2/Qt init without a real X server (fallback when
# Weston is absent). gosu: drop to the Weston UID after root-only device setup.
RUN apt-get update && apt-get install -y --no-install-recommends xvfb gosu \
    && rm -rf /var/lib/apt/lists/*

COPY start.sh /app/start.sh
RUN chmod +x /app/start.sh

ENTRYPOINT ["/app/start.sh"]
