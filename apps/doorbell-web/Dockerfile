# doorbell-web — the on-device dashboard (:8070).
#
# Deliberately tiny: a slim Python base + Flask. It holds no AI runtime and no
# cv2 — it only reads the SQLite + thumbnails the `doorbell` app already wrote.
# That keeps this image small and lets the dashboard update on its own cadence,
# independent of the (large) inference image.
FROM python:3.12-slim

ARG DEBIAN_FRONTEND=noninteractive
ENV PYTHONUNBUFFERED=1 \
    DOORBELL_STATE_DIR=/var/doorbell \
    DOORBELL_WEB_PORT=8070

WORKDIR /srv
COPY requirements.txt /srv/requirements.txt
RUN pip install --no-cache-dir -r requirements.txt
COPY app /srv/app

EXPOSE 8070

# A production run uses gunicorn; Flask's dev server is fine for a single-board
# dashboard with a handful of LAN clients. Swap in gunicorn if you expect load.
CMD ["python", "/srv/app/server.py"]
