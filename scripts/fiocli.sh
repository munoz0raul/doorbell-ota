#!/usr/bin/env bash
# fiocli.sh — run the admin fiocli against your own update-server for ad-hoc
# queries (devices list, updates tail, rollouts, …).
#
# fiocli is not on the host PATH — it ships inside the fioserver image. This is a
# thin passthrough to the in-container binary with the persisted login context
# (update-server/.config/satcli.yaml, written by fio-login.sh). The release
# scripts call fiocli the same way internally; this is the handle for everything
# they don't wrap.
#
#   ./fiocli.sh devices list
#   ./fiocli.sh updates list
#   ./fiocli.sh updates tail <version> --rollout <name> --until-done
#   ./fiocli.sh updates create-rollout <version> <name> --groups <group>
#
# Prereq: scripts/fio-login.sh once. Talks to localhost:8080 — run it ON the box.
set -euo pipefail
. "$(cd -- "$(dirname -- "$0")" && pwd)/lib-release.sh"

case "${1:-}" in -h|--help) usage "$0"; exit 0;; esac
require_cmd docker
ensure_fio_image
ensure_logged_in
fiocli "$@"
