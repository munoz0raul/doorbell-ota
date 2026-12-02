#!/usr/bin/env bash
# release-os.sh — build the QLI OS image and publish it as an OS Target on `main`.
#
# This is the OS lane of the release model (DECISIONS.md): run it ON the build/
# update box when you want a NEW platform image to reach devices. It is deliberate
# — nothing ships until you run it — so it IS the safety boundary.
#
# What it does:
#   1. (optional) build the image with build-os.sh      — skip with --no-build
#   2. locate the deploy ostree_repo + flashable tarball
#   3. carry the CURRENTLY-LIVE apps forward from the latest `main` Target
#      (an OS update changes the ostree hash, not the running apps)
#   4. `fiocli updates upload main <version> <dir>` — the server probes the
#      hardware-id + ostree hash from the ostree_repo and TUF-signs the Target
#   5. (optional) create a rollout, cut a GitHub Release with the .qcomflash
#      tarball, and tag the git tree
#
# The server host/IP is NEVER passed here: fiocli talks to localhost:8080 (see
# lib-release.sh). Prereq: run scripts/fio-login.sh once.
#
#   ./release-os.sh                         # build + publish to main
#   ./release-os.sh --no-build              # publish the last build as-is
#   ./release-os.sh --rollout all --gh-release --git-tag --yes
#   ./release-os.sh --dry-run               # show the plan, touch nothing
set -euo pipefail
. "$(cd -- "$(dirname -- "$0")" && pwd)/lib-release.sh"

VERSION=""; MESSAGE=""; NO_BUILD=0; ROLLOUT=""; GH_RELEASE=0; GIT_TAG=0
while [ $# -gt 0 ]; do
  case "$1" in
    --version)    VERSION="$2"; shift 2;;
    --message|-m) MESSAGE="$2"; shift 2;;
    --no-build)   NO_BUILD=1; shift;;
    --rollout)    ROLLOUT="$2"; shift 2;;
    --gh-release) GH_RELEASE=1; shift;;
    --git-tag)    GIT_TAG=1; shift;;
    --yes|-y)     ASSUME_YES=1; shift;;
    --dry-run|-n) DRY_RUN=1; shift;;
    -h|--help)    usage "$0"; exit 0;;
    *) die "unknown arg: $1";;
  esac
done

require_cmd docker jq ostree
VERSION="${VERSION:-$(default_version)}"
MESSAGE="${MESSAGE:-OS release ${VERSION}}"
log "OS release ${VERSION}  (board=${BOARD}, tag=${TAG})"

# 1) Build (unless reusing the last build) ------------------------------------
if [ "$NO_BUILD" = 1 ]; then
  info "--no-build: reusing the existing deploy artifacts"
else
  log "building image with build-os.sh"
  run "${REPO_ROOT}/build-os.sh" --kasfile "kas/${BOARD}.yml" \
      ${DL_DIR:+--dl-dir "$DL_DIR"} ${SSTATE_DIR:+--sstate-dir "$SSTATE_DIR"}
fi

# 2) Locate artifacts ----------------------------------------------------------
DEPLOY="$(deploy_dir)"
OSTREE_REPO="${DEPLOY}/ostree_repo"
[ -d "$OSTREE_REPO" ] || die "no ostree_repo at ${OSTREE_REPO} — build first (drop --no-build)"
FLASH_TARBALL="$(ls -t "${DEPLOY}"/*.qcomflash.tar.gz 2>/dev/null | head -n1 || true)"
OSTREE_HASH="$(ostree_commit_of "$OSTREE_REPO")" || die "could not read ostree commit from ${OSTREE_REPO}"
info "ostree commit: ${OSTREE_HASH}"
info "flashable:     ${FLASH_TARBALL:-<none found>}"

# 3) Assemble the upload dir ---------------------------------------------------
# fiocli uploads only the top-level apps/ + ostree_repo/ of this dir. Hardlink the
# ostree_repo in (same filesystem → instant, no extra space); the server probes
# the hardware-id + ostree hash from it, so we pass neither.
STAGE="${RELEASE_DIR}/os-${VERSION}"
log "assembling upload dir: ${STAGE}"
run rm -rf "$STAGE"
run mkdir -p "$STAGE"
run cp -al "$OSTREE_REPO" "${STAGE}/ostree_repo"

# 4) Carry apps forward + upload ----------------------------------------------
APPS_FLAGS=()
if [ "$DRY_RUN" = 1 ]; then
  info "(dry-run) would read the latest ${TAG} Target's apps and carry them forward"
else
  ensure_logged_in
  log "reading the live ${TAG} Target to carry its apps forward"
  TUF_JSON="$(latest_target_tuf "$TAG" || true)"
  if [ -n "$TUF_JSON" ]; then
    # Fill APPS_FLAGS from the current Target's app set (name=sha256 pairs).
    while IFS= read -r line; do [ -n "$line" ] && APPS_FLAGS+=("$line"); done \
      < <(printf '%s' "$TUF_JSON" | tuf_apps_flags)
    info "carrying forward apps: ${APPS_FLAGS[*]:-<none>}"
  else
    warn "no existing ${TAG} Target — publishing an OS-only Target (apps can be added by release-app.sh)"
  fi
fi

log "uploading OS Target ${TAG}/${VERSION}"
run_fiocli updates upload "$TAG" "$VERSION" "$STAGE" \
  --version "$VERSION" --name "$VERSION" "${APPS_FLAGS[@]}"

# 5a) Rollout (optional) -------------------------------------------------------
if [ -n "$ROLLOUT" ]; then
  log "creating rollout '${ROLLOUT}' for ${VERSION}"
  # This server version requires create-rollout to name --groups or --uuids (no
  # implicit "all"). "--rollout all" -> every currently-enrolled device by UUID;
  # anything else -> that comma-separated group list.
  if [ "$ROLLOUT" = "all" ]; then
    UUIDS="$(all_device_uuids)"
    if [ -z "$UUIDS" ]; then
      warn "no devices enrolled yet — nothing to roll out to. The Target is published on ${TAG}; re-run with --rollout all once the board self-enrolls (or roll out to its UUID/group then)."
    else
      run_fiocli updates create-rollout "$VERSION" "os-${VERSION}" --uuids "$UUIDS"
    fi
  else
    run_fiocli updates create-rollout "$VERSION" "os-${VERSION}" --groups "$ROLLOUT"
  fi
else
  info "no --rollout: Target uploaded but not rolled out (devices on ${TAG} pick it up per their rollouts)"
fi

# 5b) GitHub Release with the flashable image (optional) -----------------------
if [ "$GH_RELEASE" = 1 ]; then
  if [ -z "$FLASH_TARBALL" ]; then
    warn "--gh-release: no .qcomflash.tar.gz found; skipping"
  elif ! command -v gh >/dev/null 2>&1; then
    warn "--gh-release: gh CLI not found; skipping"
  elif confirm "Publish GitHub Release os-${VERSION} with $(basename "$FLASH_TARBALL") (~$(du -h "$FLASH_TARBALL" 2>/dev/null | cut -f1))?"; then
    run gh release create "os-${VERSION}" "$FLASH_TARBALL" \
      --title "OS ${VERSION}" --notes "${MESSAGE}
ostree: ${OSTREE_HASH}"
  fi
fi

# 5c) Git tag (optional; only if this tree is a git clone) ---------------------
if [ "$GIT_TAG" = 1 ]; then
  if git -C "$REPO_ROOT" rev-parse --git-dir >/dev/null 2>&1; then
    run git -C "$REPO_ROOT" tag -a "os-${VERSION}" -m "$MESSAGE"
    info "tagged os-${VERSION} (push with: git -C ${REPO_ROOT} push --tags)"
  else
    warn "--git-tag: ${REPO_ROOT} is not a git clone (rsync'd?); skipping tag"
  fi
fi

log "OS release ${VERSION} complete"
[ "$DRY_RUN" = 1 ] && info "(dry-run — nothing was uploaded or published)"
