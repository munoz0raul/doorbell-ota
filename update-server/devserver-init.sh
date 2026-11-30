#!/usr/bin/env bash
# devserver-init.sh — the ONE-TIME key ceremony for your self-hosted update-server.
#
# This creates the datadir and everything that makes you your own Foundries:
#   • the TUF root + signing keys  (sign every Target)
#   • the mTLS PKI root            (mint every device's client certificate)
#   • the default admin:admin user
#
# Run it ONCE. Running it again against a populated datadir is refused by fioserver
# (it won't clobber your keys). The DNS name / IP you pass here is burned into the
# server TLS certificate and, at enrollment, into every device's sota.toml — so
# decide it now and keep it stable. Changing it later means re-init + re-enroll.
#
#   DNSNAME=doorbell-ota.lan SERVER_IP=10.0.0.5 ./devserver-init.sh
#
# After it finishes:  docker compose up -d   then  docs/04 Part 3 (enroll a device).
set -euo pipefail
cd -- "$(dirname -- "$(readlink -f -- "$0")")"

# Load .env if present (DNSNAME / SERVER_IP / UPDATE_SERVER_REF). Never commit .env.
[ -f .env ] && set -a && . ./.env && set +a

DNSNAME="${DNSNAME:-demo-server.local}"
SERVER_IP="${SERVER_IP:-}"
# Optional non-default admin password (otherwise the server seeds admin:admin,
# which you MUST change in the UI immediately after init).
ADMIN_PASSWORD="${ADMIN_PASSWORD:-}"

echo "== update-server key ceremony =="
echo "   dnsname:  ${DNSNAME}"
echo "   ip:       ${SERVER_IP:-<none> (devices must resolve the dnsname)}"
echo

# Build the image if needed, then run devserver-init as a one-shot container that
# writes into the SAME named volume the serve service uses.
docker compose build fioserver

# Current fioserver devserver-init takes only --dnsname / --ip / --admin-password
# (older trees also had --tlsexpirydays / --caexpirydays; those were removed).
init_args=(devserver-init --dnsname "${DNSNAME}")
[ -n "${SERVER_IP}" ]      && init_args+=(--ip "${SERVER_IP}")
[ -n "${ADMIN_PASSWORD}" ] && init_args+=(--admin-password "${ADMIN_PASSWORD}")

docker compose run --rm fioserver "${init_args[@]}"

cat <<EOF

== done ==
The datadir volume now holds your TUF + PKI keys. THIS IS THE CROWN JEWELS:
  • back it up:   docker run --rm -v doorbell-ota_datadir:/d -v "\$PWD":/b \\
                    debian:bookworm-slim tar czf /b/datadir-backup.tgz -C /d .
  • NEVER commit it, and rotate the default admin:admin password in the UI now.

Next:
  docker compose up -d            # start UI :8080 + gateway :8443
  # log in at  http://${DNSNAME}:8080/   (admin:admin — change it)
  # enroll your first device:  docs/04 Part 3  /  scripts/fio-enroll.sh
EOF
