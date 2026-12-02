#!/bin/sh
#
# doorbell-auto-register — zero-touch first-boot enrollment with your
# self-hosted update-server. Mirrors meta-foundries' lmp-device-auto-register,
# but for the QLI image and driven by a baked, revocable registration token.
#
# It runs ONCE, before aktualizr-lite, only while the device is unprovisioned
# (no /var/sota/sota.toml). It reads the provisioning inputs baked at build time
# into /etc/doorbell/auto-register.env (see the recipe), registers over the
# server's token-authorized POST /v1/devices — no human approval — and lets
# fio-device-register drop the minted cert + sota.toml into /var/sota.
#
# If no real token/server was baked (the committed sentinel), it stays inert and
# the device simply waits for a manual `fio-enroll.sh` (docs/04). So the public
# repo always builds an image that CANNOT silently phone home.
set -eu

ENVFILE=/etc/doorbell/auto-register.env
SOTA=/var/sota/sota.toml
SENTINEL_API="http://demo-server.local:8080/v1/devices"

log() { echo "doorbell-auto-register: $*"; }

if [ -f "$SOTA" ]; then
    log "already provisioned ($SOTA present); nothing to do"
    exit 0
fi

if [ ! -f "$ENVFILE" ]; then
    log "no $ENVFILE; staying unprovisioned (enroll manually with fio-enroll.sh)"
    exit 0
fi

# shellcheck disable=SC1090
. "$ENVFILE"
API_TOKEN="${API_TOKEN:-}"
DEVICE_API="${DEVICE_API:-}"
TAG="${TAG:-main}"
HWID="${HWID:-}"
DNSNAME="${DNSNAME:-demo-server.local}"

# ensure_hosts_alias — pin the server's DNS name to its IP in /etc/hosts.
# sota.toml is written IP-based, but the app-bundle's container-registry host is
# the server's DNSNAME (docs/04). On a LAN with no DNS/mDNS for that name the app
# install fails with "lookup <dnsname>: no such host". If we reach the server by
# IP, map that name to the IP here (idempotent; /etc survives OSTree merges).
ensure_hosts_alias() {
    _api="$1"; _dns="$2"
    [ -n "$_dns" ] || return 0
    # host[:port] from http://host:port/path
    _host=$(printf '%s' "$_api" | sed -e 's#^[a-z][a-z]*://##' -e 's#[:/].*$##')
    [ -n "$_host" ] || return 0
    [ "$_host" = "$_dns" ] && return 0          # reached by the same name already
    # Derive an IP: the host itself if it's a bare IPv4, else resolve it.
    case "$_host" in
        *[!0-9.]*) _ip=$(getent hosts "$_host" 2>/dev/null | awk '{print $1; exit}') ;;
        *)         _ip="$_host" ;;
    esac
    [ -n "$_ip" ] || { log "could not derive server IP for ${_dns}; skipping /etc/hosts alias"; return 0; }
    if getent hosts "$_dns" 2>/dev/null | grep -q "^${_ip}[[:space:]]"; then
        return 0                                 # already maps correctly
    fi
    log "mapping ${_dns} -> ${_ip} in /etc/hosts"
    printf '%s\t%s\n' "$_ip" "$_dns" >> /etc/hosts
}

if [ -z "$API_TOKEN" ] || [ -z "$DEVICE_API" ] || [ "$DEVICE_API" = "$SENTINEL_API" ]; then
    log "no real token/server baked (sentinel); staying unprovisioned (enroll manually with fio-enroll.sh)"
    exit 0
fi

# meta-foundries ships the tool as fio-device-register (older trees: lmp-device-register).
reg="$(command -v fio-device-register || command -v lmp-device-register || true)"
if [ -z "$reg" ]; then
    log "ERROR: no fio-device-register on this image; cannot auto-register"
    exit 1
fi

NAME="$(hostname)"
log "registering '$NAME' (tag=$TAG, hwid=${HWID:-<default>}) with $DEVICE_API"

set -- --api-token "$API_TOKEN" --device-api "$DEVICE_API" --name "$NAME" --tag "$TAG"
[ -n "$HWID" ] && set -- "$@" --hwid "$HWID"

if "$reg" "$@"; then
    log "registered; cert + sota.toml written to /var/sota — aktualizr-lite can start"
    # Make the app-bundle's registry hostname resolvable (see helper above).
    ensure_hosts_alias "$DEVICE_API" "$DNSNAME"
    # Best-effort: drop the shared provisioning token from the running system so a
    # fielded device doesn't carry it at rest. NOTE: /etc is an OSTree 3-way merge,
    # so this file can reappear after an OS update — the real mitigation is to
    # REVOKE the token at the server once your fleet is provisioned (docs/04).
    rm -f "$ENVFILE" 2>/dev/null || true
    exit 0
fi

log "ERROR: registration failed; leaving device unprovisioned to retry next boot"
exit 1
