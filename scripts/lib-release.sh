#!/usr/bin/env bash
# lib-release.sh — shared helpers for release-os.sh and release-app.sh.
#
# The release model (see DECISIONS.md): `git push` is only source control; a
# release is a deliberate script run ON the build/update box. These helpers wrap
# the two real tools that mint a Target — `fiocli` and `composectl` — both of which
# ship INSIDE the fioserver image, not on the host. We invoke them with
# `docker run --network host` against that image so the host needs nothing but
# docker + jq, and the client reaches the server on localhost:8080 (and the scratch
# registry on localhost:5000). The admin login context persists on the host under
# update-server/.config/ (gitignored) so it survives across runs.
#
# Source it, never execute it:   . "$(dirname "$0")/lib-release.sh"
set -euo pipefail

# ── Locations ────────────────────────────────────────────────────────────────
# REPO_ROOT is the dir that holds kas/, apps/, update-server/. Resolve from this
# file's location so the scripts work regardless of the caller's CWD.
LIB_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${LIB_DIR}/.." && pwd)"
US_DIR="${REPO_ROOT}/update-server"
FIO_IMAGE="${FIO_IMAGE:-doorbell-ota/fioserver:local}"   # built by update-server/docker-compose.yml
FIO_CONFIG_DIR="${FIO_CONFIG_DIR:-${US_DIR}/.config}"    # holds satcli.yaml (gitignored)
RELEASE_DIR="${RELEASE_DIR:-${REPO_ROOT}/.release}"      # scratch upload dirs (gitignored)

# The admin control-plane URL the release box uses to reach its OWN server. This is
# NOT the device gateway (:8443) and NOT the public DNSNAME — it is always local,
# because releases only ever run on the box that hosts fioserver.
FIO_SERVER_URL="${FIO_SERVER_URL:-http://localhost:8080}"
# The scratch registry composectl publishes app content through. The device never
# touches it (content is bundled into the Target), so it stays on localhost.
FIO_REGISTRY="${FIO_REGISTRY:-localhost:5000}"

# IQ-9075 is the only board this tutorial targets.
BOARD="${BOARD:-iq-9075-evk}"
HARDWARE_ID="${HARDWARE_ID:-iq-9075-evk}"
TAG="${TAG:-main}"                                       # single tag; devices subscribe to it

# Global behaviour flags, set by the callers' arg parsing.
DRY_RUN="${DRY_RUN:-0}"
ASSUME_YES="${ASSUME_YES:-0}"

# ── Logging ──────────────────────────────────────────────────────────────────
_c() { [ -t 2 ] && printf '\033[%sm' "$1" >&2 || true; }
log()  { _c '1;34'; printf '==> %s\n' "$*" >&2; _c 0; }
info() { printf '    %s\n' "$*" >&2; }
warn() { _c '1;33'; printf 'WARN: %s\n' "$*" >&2; _c 0; }
die()  { _c '1;31'; printf 'ERROR: %s\n' "$*" >&2; _c 0; exit 1; }

# run — echo a command, then run it (or just echo under --dry-run).
run() {
  printf '  + %s\n' "$*" >&2
  [ "$DRY_RUN" = 1 ] && return 0
  "$@"
}

# confirm — gate an outward-facing / destructive action. Auto-yes under --yes.
confirm() {
  local prompt="${1:-Proceed?}"
  [ "$ASSUME_YES" = 1 ] && return 0
  [ "$DRY_RUN" = 1 ] && { info "(dry-run) would ask: ${prompt}"; return 0; }
  local ans
  printf '%s [y/N] ' "$prompt" >&2
  read -r ans || true
  case "$ans" in y|Y|yes|YES) return 0;; *) return 1;; esac
}

require_cmd() {
  local missing=0 c
  for c in "$@"; do command -v "$c" >/dev/null 2>&1 || { warn "missing required command: $c"; missing=1; }; done
  [ "$missing" = 0 ] || die "install the missing command(s) above and retry"
}

# usage <file> — print only the leading comment banner (skip the shebang, stop at
# the first non-comment line) so --help doesn't dump the mid-body section markers.
usage() { awk 'NR==1 && /^#!/ {next} /^#/ {sub(/^# ?/,""); print; next} {exit}' "$1"; }

# ── fiocli / composectl wrappers ─────────────────────────────────────────────
# Both run inside the fioserver image on the host network. The repo is bind-mounted
# at the SAME path inside the container, and the container CWD is set to the host
# CWD, so any directory argument (e.g. the upload dir) resolves identically on both
# sides. The config dir is mounted so the login context persists on the host.
_fio_image_present() { docker image inspect "$FIO_IMAGE" >/dev/null 2>&1; }

ensure_fio_image() {
  _fio_image_present && return 0
  log "building fioserver image (${FIO_IMAGE}) — one-time"
  run docker compose -f "${US_DIR}/docker-compose.yml" build fioserver
}

_tool() {                      # _tool <entrypoint> [args...]
  local ep="$1"; shift
  docker run --rm --network host \
    -v "${FIO_CONFIG_DIR}:/cfg" \
    -v "${REPO_ROOT}:${REPO_ROOT}" -w "$PWD" \
    --entrypoint "$ep" "$FIO_IMAGE" "$@"
}

# fiocli always carries the persistent config path. Lifecycle noise from docker
# goes to stderr; fiocli's own output stays on stdout for clean capture.
# NB: this fiocli build spells the config flag `--config` (global/persistent) —
# there is no `-f` shorthand; passing `-f` dies with "unknown shorthand flag".
fiocli()     { _tool fiocli --config /cfg/satcli.yaml "$@"; }
composectl() { _tool composectl "$@"; }

# run_fiocli / run_composectl — the --dry-run-aware forms for mutating calls.
run_fiocli()     { printf '  + fiocli %s\n' "$*" >&2;     [ "$DRY_RUN" = 1 ] && return 0; fiocli "$@"; }
run_composectl() { printf '  + composectl %s\n' "$*" >&2; [ "$DRY_RUN" = 1 ] && return 0; composectl "$@"; }

# The _tool containers run as root, so anything they write into a bind-mounted
# path (composectl's app bundle under apps/, the publish digest file at mode 0640)
# is owned by root on the host. The unprivileged release user then can neither read
# those files nor `rm -rf` the dirs that hold them. Rather than run the tools as the
# host user (which breaks skopeo's registry copies inside the image), we do the two
# host-side touches that hit root-owned content THROUGH the same image, as root:
#   cat_root <file> — read a root-owned file's contents to stdout.
#   rm_root  <path> — remove a path that may contain root-owned bundle content.
cat_root() { _tool cat "$1"; }
rm_root()  { [ -e "$1" ] || return 0; _tool rm -rf "$1"; }

ensure_logged_in() {
  [ -f "${FIO_CONFIG_DIR}/satcli.yaml" ] || die \
    "no fiocli context at ${FIO_CONFIG_DIR}/satcli.yaml — run scripts/fio-login.sh once first"
}

# ── Carry-forward: read the current newest Target on a tag ───────────────────
# The Foundries model ties an ostree hash AND an app set into every Target. An OS
# release changes the ostree hash but keeps the running apps; an app release keeps
# the ostree hash but changes the apps. Both therefore need to read "what's live
# now". We do that from the raw TUF metadata (stable schema), not fiocli's
# human table.

# latest_update_name <tag> — newest update NAME on the tag, or empty.
latest_update_name() {
  local tag="$1"
  # `updates list` columns: NAME TAG "UPLOADED AT" DEVICE_COUNT UPLOADED_BY.
  # NAME/TAG/timestamp have no spaces, so the first three whitespace fields are
  # safe. RFC3339 sorts lexically == chronologically; take the last (newest).
  fiocli updates list 2>/dev/null \
    | awk 'NR>1 && $1!="NAME" {print $3, $2, $1}' \
    | awk -v tag="$tag" '$2==tag {print $1, $3}' \
    | sort | tail -n1 | awk '{print $2}'
}

# all_device_uuids — comma-joined UUIDs of every enrolled device, empty if none.
# This server version's `create-rollout` dropped the implicit "all" wave: a rollout
# MUST name --groups or --uuids. "--rollout all" therefore means "every device I can
# see right now", which we resolve to their UUIDs here. `devices list --columns uuid`
# gives a single clean column (header row skipped).
all_device_uuids() {
  fiocli devices list --columns uuid 2>/dev/null \
    | awk 'NR>1 && NF && $1!="UUID" {print $1}' \
    | paste -sd, -
}

# latest_target_tuf <tag> — raw TUF JSON of the newest Target on the tag (stdout),
# empty if none exist yet.
latest_target_tuf() {
  local tag="$1" name
  name="$(latest_update_name "$tag")" || true
  [ -n "$name" ] || return 0
  # `updates show --tuf-details` prints human "# Rollout summary" / "# Rollout
  # history" sections *before* the "# TUF metadata" JSON object, so piping the
  # whole thing to jq dies with "Invalid numeric literal at line 1, column 2".
  # Emit only the JSON — from its first top-level `{` (column 1) to EOF.
  fiocli updates show "$name" --tuf-details 2>/dev/null | sed -n '/^{/,$p'
}

# tuf_ostree_hash — the OS commit hash pinned in a Target's TUF JSON (stdin).
tuf_ostree_hash() {
  jq -r '."targets.json".signed.targets | to_entries[0].value.hashes.sha256 // empty'
}

# tuf_apps_flags — emit repeated `--apps name=sha256` for each app in the Target.
# The TUF custom.docker_compose_apps.<name>.uri is "<registry>/<name>-app@sha256:<h>";
# fiocli upload wants name=<h>, so strip to the hash after @sha256:.
tuf_apps_flags() {
  jq -r '
    ."targets.json".signed.targets
    | to_entries[0].value.custom.docker_compose_apps // {}
    | to_entries[]
    | "--apps\n\(.key)=\(.value.uri | capture("@sha256:(?<h>[0-9a-f]+)").h)"
  '
}

# ── Versioning ───────────────────────────────────────────────────────────────
# The Target version must be a *monotonic* integer that fits in a signed 32-bit
# int: the device's aktualizr-lite parses this field with std::stoi(), whose
# ceiling is 2147483647. A YYYYMMDDHHMMSS timestamp (14 digits, ~2e13) overflows
# it — stoi throws std::out_of_range, the Target is silently discarded, and the
# device logs "Invalid version number format: stoi" / "no target for hwid".
# UTC epoch-seconds is monotonic, server-side only, and stays < INT_MAX until
# 2038-01-19 — a safe drop-in. (FoundriesFactory itself uses a small incrementing
# CI build number; epoch-seconds matches that ordering without external state.)
default_version() { date -u +%s; }

# ── Deploy artifact discovery (OS lane) ──────────────────────────────────────
deploy_dir() { printf '%s/build/work/build/tmp/deploy/images/%s\n' "$REPO_ROOT" "$BOARD"; }

# ostree_commit_of <ostree_repo> — the commit hash of the board ref.
ostree_commit_of() {
  local repo="$1" ref
  ref="$(ostree --repo="$repo" refs 2>/dev/null | head -n1)"
  [ -n "$ref" ] || return 1
  ostree --repo="$repo" rev-parse "$ref" 2>/dev/null
}
