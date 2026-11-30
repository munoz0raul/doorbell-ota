#!/usr/bin/env bash
# fio-login.sh — ONE-TIME: configure the admin fiocli context the release scripts
# use to talk to your own update-server.
#
# fiocli ships inside the fioserver image and stores its context in satcli.yaml.
# We persist that file on the host under update-server/.config/ (gitignored) and
# point it at the server's LOCAL control-plane URL (http://localhost:8080) — the
# release scripts always run on the box that hosts fioserver, so localhost is
# correct and nothing host-specific ever lands in git.
#
# Authentication (two ways):
#   • API token (recommended, non-interactive): mint one in the web UI
#     (http://<server>:8080 → log in as admin → API tokens) and pass it here.
#         ./fio-login.sh --token <API_TOKEN>
#     or via env:   FIO_TOKEN=<API_TOKEN> ./fio-login.sh
#   • OAuth2 device flow (interactive): omit --token; fiocli prints a URL + code.
#     The URL is printed as http://localhost:8080/... — open it on the box's
#     browser, or substitute the server's reachable name/IP for localhost.
#         ./fio-login.sh
#
# Re-run it to refresh an expired token; it only rewrites the context.
set -euo pipefail
. "$(cd -- "$(dirname -- "$0")" && pwd)/lib-release.sh"

CONTEXT="local"
TOKEN="${FIO_TOKEN:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --token)   TOKEN="$2"; shift 2;;
    --context) CONTEXT="$2"; shift 2;;
    --url)     FIO_SERVER_URL="$2"; shift 2;;
    -h|--help)    usage "$0"; exit 0;;
    *) die "unknown arg: $1";;
  esac
done

require_cmd docker
ensure_fio_image
mkdir -p "$FIO_CONFIG_DIR"

log "configuring fiocli context '${CONTEXT}' -> ${FIO_SERVER_URL}"
if [ -n "$TOKEN" ]; then
  fiocli login "$CONTEXT" "$FIO_SERVER_URL" --token "$TOKEN" --set-default
else
  warn "no --token given; starting the interactive OAuth2 device flow"
  info "a verification URL + user code will be printed below — approve it in a browser"
  fiocli login "$CONTEXT" "$FIO_SERVER_URL" --set-default
fi

log "done — context saved to ${FIO_CONFIG_DIR}/satcli.yaml (gitignored)"
info "verify with:  scripts/release-os.sh --dry-run"
