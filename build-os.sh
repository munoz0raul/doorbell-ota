#!/usr/bin/env bash
# build-os.sh — build the doorbell QLI image with kas-container + bitbake.
#
# A thin wrapper over `kas-container` so the same command runs on a laptop and on
# the build/release box. `scripts/release-os.sh` calls it; you can also run it
# directly. It never hard-codes a host path: the download + sstate caches come
# from env/flags, so the box points them at its shared caches and a laptop uses
# ./build/.
#
#   ./build-os.sh --kasfile kas/iq-9075-evk.yml
#   ./build-os.sh --kasfile kas/iq-9075-evk.yml --dl-dir /caches/downloads \
#                 --sstate-dir /caches/sstate --lock locks/qli-2.1.lock.yml
#
# Requires: docker (kas-container runs bitbake in a pinned container), ~50 GB free.
set -euo pipefail
cd -- "$(dirname -- "$(readlink -f -- "$0")")"

KAS_CONTAINER_VERSION="${KAS_CONTAINER_VERSION:-5.4}"   # pin the kas-container image
action="build"
builddir="${BUILDDIR:-$PWD/build}"
dl_dir="${DL_DIR:-${builddir}/downloads}"
sstate_dir="${SSTATE_DIR:-${builddir}/sstate-cache}"
kas_workdir="${builddir}/work"
kasfile=""
lockfile="${LOCKFILE:-locks/qli-2.1.lock.yml}"
target="${TARGET:-}"

help() {
    cat <<EOF
Usage: build-os.sh --kasfile <file> [options]
  --kasfile FILE    kas config to build (required), e.g. kas/iq-9075-evk.yml
  --action A        build | shell          (default: ${action})
  --builddir DIR    build output root      (default: ${builddir})
  --dl-dir DIR      Yocto downloads cache   (default: ${dl_dir})
  --sstate-dir DIR  Yocto sstate cache      (default: ${sstate_dir})
  --lock FILE       kas lock pinning Qualcomm layers (default: ${lockfile})
  --target IMAGE    override the kas target image
Env equivalents: BUILDDIR, DL_DIR, SSTATE_DIR, LOCKFILE, TARGET, KAS_CONTAINER_VERSION.
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --kasfile)   kasfile="$2"; shift 2;;
        --action)    action="$2"; shift 2;;
        --builddir)  builddir="$2"; shift 2;;
        --dl-dir)    dl_dir="$2"; shift 2;;
        --sstate-dir) sstate_dir="$2"; shift 2;;
        --lock)      lockfile="$2"; shift 2;;
        --target)    target="$2"; shift 2;;
        -h|--help)   help; exit 0;;
        *) echo "unknown arg: $1" >&2; help; exit 2;;
    esac
done
[ -n "$kasfile" ] || { echo "ERROR: --kasfile is required" >&2; help; exit 2; }

mkdir -p "$builddir" "$dl_dir" "$sstate_dir" "$kas_workdir"

# kas-container needs these exported so bitbake reuses the shared caches.
export DL_DIR="$dl_dir"
export SSTATE_DIR="$sstate_dir"
export KAS_WORK_DIR="$kas_workdir"

# The lock file is layered on top of the board kas file (colon-separated list).
# It is optional: without it, the board kas file's `branch:` pin is used (works,
# but less reproducible). With it, exact commits override the branch. See locks/.
if [ -f "$lockfile" ]; then
    kas_arg="${kasfile}:${lockfile}"
else
    echo "NOTE: lock '${lockfile}' not found; building from branch pins (see locks/README.md)" >&2
    kas_arg="${kasfile}"
fi

# Per-box overlay (gitignored): real update-server address + zero-touch
# registration token (see kas/site.yml.example, docs/04). Appended LAST so its
# `=` assignments override the sentinels in kas/common.yml. Absent => the image
# falls back to manual fio-enroll.sh; the build still works.
site_overlay="${SITE_OVERLAY:-kas/site.yml}"
if [ -f "$site_overlay" ]; then
    kas_arg="${kas_arg}:${site_overlay}"
fi

echo "== doorbell OS build =="
echo "   kas:     ${kas_arg}"
echo "   site:    $( [ -f "$site_overlay" ] && echo "${site_overlay} (zero-touch enroll)" || echo "<none> (manual enroll)" )"
echo "   target:  ${target:-<from kas>}"
echo "   dl:      ${dl_dir}"
echo "   sstate:  ${sstate_dir}"

# Download kas-container launcher if not on PATH (pinned version).
KAS="$(command -v kas-container || true)"
if [ -z "$KAS" ]; then
    KAS="${builddir}/kas-container"
    if [ ! -x "$KAS" ]; then
        echo "-- fetching kas-container ${KAS_CONTAINER_VERSION}"
        curl -fsSL -o "$KAS" \
          "https://raw.githubusercontent.com/siemens/kas/${KAS_CONTAINER_VERSION}/kas-container"
        chmod +x "$KAS"
    fi
fi

if [ "$action" = "shell" ]; then
    exec "$KAS" shell "$kas_arg"
fi

if [ -n "$target" ]; then
    "$KAS" build "$kas_arg" --target "$target"
else
    "$KAS" build "$kas_arg"
fi

echo "== done. Artifacts under: ${builddir}/work/build/tmp/deploy/images/ =="
