#!/usr/bin/env bash
# fio-enroll.sh — MANUALLY enroll THIS device with your self-hosted update-server.
#
# This is the one-off / fallback path. A production image bakes a registration
# token (kas/site.yml, docs/03 §1.5) and SELF-ENROLLS on first boot via the
# doorbell-auto-register service — no human, no user code (docs/04 §3a). Use this
# script when no token was baked, or to bring up a single board by hand.
#
# Run it ON the board (over SSH). It calls fio-device-register (shipped by
# meta-foundries in the QLI image from docs/03), which:
#   • generates a device key + CSR locally,
#   • POSTs the CSR to the server's /v1/devices,
#   • writes the minted client cert + root.crt + a ready sota.toml into /var/sota,
#   • prints a USER CODE you approve once (UI or `fiocli devices approve`).
#
# No server host/IP is hard-coded here — pass it. The tag decides which Targets
# this device is eligible for (docs/05 uploads Targets under a tag).
#
#   ./fio-enroll.sh --server http://demo-server.local:8080 --name front-door --tag main
#
# After approval the device starts polling the gateway (:8443) automatically.
set -euo pipefail

SERVER=""; NAME="$(hostname)"; TAG="main"
while [ $# -gt 0 ]; do
  case "$1" in
    --server) SERVER="$2"; shift 2;;
    --name)   NAME="$2";   shift 2;;
    --tag)    TAG="$2";    shift 2;;
    -h|--help) grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 0;;
    *) echo "unknown arg: $1" >&2; exit 2;;
  esac
done
[ -n "$SERVER" ] || { echo "ERROR: --server http://<host>:8080 is required" >&2; exit 2; }

echo "== enrolling '${NAME}' (tag=${TAG}) with ${SERVER} =="
# The two APIs live under the UI/API port (8080); the gateway (8443) is baked into
# the returned sota.toml, so you never spell it out here.
sudo fio-device-register \
  --device-api="${SERVER}/v1/devices" \
  --oauth-api="${SERVER}/oauth2" \
  --name "${NAME}" \
  --tag  "${TAG}"

cat <<EOF

A USER CODE was printed above. Approve it ONCE:
  • Web:  ${SERVER}/  → Devices → approve, or
  • CLI:  scripts/fiocli.sh devices approve <user-code>   (on the update-server box; docs/04)

Then watch the device start pulling:
  journalctl -fu aktualizr-lite
EOF
