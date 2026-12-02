#!/usr/bin/env bash
# release-app.sh — build the doorbell + doorbell-web containers and publish them
# as an APP Target on `main`, reusing the OS commit the latest OS Target already
# ships.
#
# This is the app lane of the release model (DECISIONS.md). App updates are
# container-only: no reboot, far faster cadence than the OS build. The Target keeps
# the CURRENT ostree hash (pulled from the newest `main` Target) and swaps in the
# new app content — so run release-os.sh at least once first.
#
# Mechanics (straight from update-server/docs/build-an-update.md):
#   1. resolve the ostree hash to reuse from the latest `main` Target
#   2. buildx the arm64 images → push to the scratch registry + export OCI layers
#   3. composectl publish (pin images by digest) + composectl pull → bundle the
#      app content into the upload dir  (the device never hits the registry;
#      content is bundled into the Target)
#   4. fiocli updates upload main <version> <dir> --ostree-hash <h> --hardware-id
#
# composectl ships inside the fioserver image and the registry is a compose
# sidecar, so the host only needs docker (+ buildx) and jq. Prereq: fio-login.sh
# once, and at least one OS Target on `main`.
#
#   ./release-app.sh                        # build both apps, publish to main
#   ./release-app.sh --dorbell-ref <sha>    # pin an exact dorbell commit
#   ./release-app.sh --rollout all --yes
#   ./release-app.sh --dry-run
set -euo pipefail
. "$(cd -- "$(dirname -- "$0")" && pwd)/lib-release.sh"

DORBELL_REPO="${DORBELL_REPO:-https://github.com/munoz0raul/dorbell}"
VERSION=""; DORBELL_REF=""; ROLLOUT=""; BUILDER="doorbell-arm64"
while [ $# -gt 0 ]; do
  case "$1" in
    --version)     VERSION="$2"; shift 2;;
    --dorbell-ref) DORBELL_REF="$2"; shift 2;;
    --rollout)     ROLLOUT="$2"; shift 2;;
    --yes|-y)      ASSUME_YES=1; shift;;
    --dry-run|-n)  DRY_RUN=1; shift;;
    -h|--help)    usage "$0"; exit 0;;
    *) die "unknown arg: $1";;
  esac
done

require_cmd docker jq git
docker buildx version >/dev/null 2>&1 || die "docker buildx is required (multi-platform OCI export)"
VERSION="${VERSION:-$(default_version)}"
log "app release ${VERSION}  (tag=${TAG})"

# 1) Which OS commit do these apps ride on? -----------------------------------
OSTREE_HASH=""
if [ "$DRY_RUN" = 1 ]; then
  info "(dry-run) would read the ostree hash from the latest ${TAG} Target"
  OSTREE_HASH="<from-latest-${TAG}-target>"
else
  ensure_logged_in
  log "resolving the ostree hash from the latest ${TAG} Target"
  TUF_JSON="$(latest_target_tuf "$TAG" || true)"
  [ -n "$TUF_JSON" ] || die "no ${TAG} Target yet — run scripts/release-os.sh first so apps have an OS to ride on"
  OSTREE_HASH="$(printf '%s' "$TUF_JSON" | tuf_ostree_hash)"
  [ -n "$OSTREE_HASH" ] || die "could not read ostree hash from the latest ${TAG} Target"
fi
info "reusing ostree hash: ${OSTREE_HASH}"

# 2) Resolve the dorbell ref so the doorbell image is reproducible -------------
if [ -z "$DORBELL_REF" ]; then
  log "resolving dorbell main -> commit"
  DORBELL_REF="$(git ls-remote "$DORBELL_REPO" refs/heads/main 2>/dev/null | cut -f1)"
  [ -n "$DORBELL_REF" ] || die "could not resolve ${DORBELL_REPO} main"
fi
info "baking dorbell @ ${DORBELL_REF}"

# Preflight the app toolchain (image carries composectl; registry is a sidecar).
ensure_fio_image
composectl --help >/dev/null 2>&1 || die \
  "composectl is not in ${FIO_IMAGE} — rebuild it: docker compose -f update-server/docker-compose.yml build fioserver"
log "ensuring scratch registry (${FIO_REGISTRY}) is up"
run docker compose -f "${US_DIR}/docker-compose.yml" up -d registry

# A docker-container builder on the host network can push to localhost:5000 and
# do the OCI export the bundle needs (the default 'docker' driver can't).
if ! docker buildx inspect "$BUILDER" >/dev/null 2>&1; then
  log "creating buildx builder '${BUILDER}'"
  run docker buildx create --name "$BUILDER" --driver docker-container \
      --driver-opt network=host --bootstrap
fi

STAGE="${RELEASE_DIR}/app-${VERSION}"
APPS_STORE="${STAGE}/apps"
# A prior run's $STAGE holds root-owned bundle content; clear it as root (see
# lib-release.sh), then recreate as the release user.
[ "$DRY_RUN" = 1 ] || rm_root "$STAGE"
run mkdir -p "$APPS_STORE"

# release_app <name> <context> [buildargs...] — build the arm64 image (pushed to
# the scratch registry + OCI-exported), then publish and pull the compose app into
# the bundle.
#
# Two subtleties broke the first attempts, both in composeapp's publish.go
# (pkg/compose/v1/publish.go: pinServiceImages):
#
#   (a) How publish resolves a service image to a digest depends on the *form* of
#       the compose `image:` ref. A TAGGED ref (`…:latest`) is resolved by looking
#       that tag up DIRECTLY in the registry (repo.Tags().Get(tag), line ~395) —
#       `--pinned-images` is consulted ONLY for an untagged/undigested ref (the
#       `default` case, line ~404). So the staged compose image must name both the
#       live scratch registry (FIO_REGISTRY) AND the exact tag we pushed, or the
#       tag lookup 404s with `Unable to find image reference(...): manifest unknown`.
#       We therefore rewrite the committed sentinel `demo-server.local/<name>:latest`
#       (docs/04, deliberately unresolvable) to `${FIO_REGISTRY}/<name>:${VERSION}`,
#       matching the `-t` tag below. --pinned-images is kept as belt-and-suspenders
#       for the digest, but the tag lookup is what actually drives resolution here.
#
#   (b) buildx's default provenance/SBOM attestations make the pushed tag point at
#       a manifest LIST carrying extra `unknown/unknown` attestation manifests, not
#       the plain arm64 image — which the pin digest (the image manifest) then no
#       longer matches. We suppress them with --provenance=false --sbom=false (the
#       flow the reference build-apps.sh uses), so the tag resolves to a single
#       clean arm64 image manifest.
#
#   (c) composectl publish only accepts Docker-schema2 manifests — its type switch
#       (publish.go: `case *schema2.DeserializedManifest` / manifestlist, else
#       `Unexpected manifest`) rejects an OCI image manifest
#       (application/vnd.oci.image.manifest.v1+json), which is what buildx's
#       registry exporter pushes by default. We force Docker media types on the
#       registry push with `oci-mediatypes=false`. (The separate type=oci export to
#       APPS_STORE stays OCI — that's the local bundle layout, not what publish
#       resolves against.)
#
# We stage only docker-compose.yml — the rest of the app dir is build context
# (Dockerfile, sources, __pycache__) baked into the image, and the bundle ships to
# every device on each OTA, so it must stay lean. The rewritten host/tag is a
# build-box detail: the device installs the bundled content by digest and never
# resolves it.
release_app() {
  local name="$1" ctx="$2"; shift 2
  local img="${FIO_REGISTRY}/${name}:${VERSION}"
  local work="${STAGE}/build/${name}"

  run rm -rf "$work"; run mkdir -p "$work"
  run cp "${ctx}/docker-compose.yml" "${work}/docker-compose.yml"
  # Align the image ref (host + tag) to exactly what we push below — see note (a).
  run sed -i -E \
      "s#(^[[:space:]]*image:[[:space:]]*)demo-server\.local/([^:[:space:]]+)(:[^[:space:]]+)?#\1${FIO_REGISTRY}/\2:${VERSION}#" \
      "${work}/docker-compose.yml"

  log "building ${name} (arm64) -> ${img}"
  run docker buildx build --builder "$BUILDER" --platform linux/arm64 \
    --provenance=false --sbom=false \
    -t "$img" "$@" \
    --metadata-file "${STAGE}/${name}.meta.json" \
    --output "type=registry,registry.insecure=true,oci-mediatypes=false" \
    --output "type=oci,dest=${APPS_STORE},tar=false" \
    "$ctx"

  # Pin the app to the exact image bytes just pushed. Take the digest from buildx's
  # own metadata — no second (possibly https) registry round-trip. If it is
  # unavailable, publish still resolves the now-live scratch registry by tag.
  local digest=""
  if [ "$DRY_RUN" != 1 ]; then
    digest="$(jq -r '."containerimage.digest" // empty' "${STAGE}/${name}.meta.json" 2>/dev/null || true)"
  fi

  # publish/pull read docker-compose.yml from CWD; run them in the staged dir. The
  # repo (incl. $STAGE under .release/) is bind-mounted at the same path in the
  # container and _tool sets the container CWD to $PWD, so the staged path resolves
  # identically on both sides.
  log "publishing compose app ${name}-app"
  ( cd "$work" && run_composectl publish -d "${STAGE}/${name}.hash" \
      ${digest:+--pinned-images "${FIO_REGISTRY}/${name}@${digest}"} \
      "${FIO_REGISTRY}/${name}-app:${VERSION}" arm64 )

  if [ "$DRY_RUN" != 1 ]; then
    # The digest file is written by the composectl container (root, mode 0640) and
    # already holds a full `sha256:<hex>` ref, so read it back as root and use it
    # verbatim — do NOT re-prefix `sha256:`.
    local hash; hash="$(cat_root "${STAGE}/${name}.hash" 2>/dev/null | tr -d '[:space:]' || true)"
    [ -n "$hash" ] || die "composectl did not produce ${name}.hash"
    ( cd "$work" && run_composectl pull --arch arm64 -i "$APPS_STORE" -s "$APPS_STORE" \
        "${FIO_REGISTRY}/${name}-app@${hash}" )
  fi
}

# 3) Build + bundle both apps --------------------------------------------------
release_app doorbell     "${REPO_ROOT}/apps/doorbell" \
  --build-arg "DORBELL_REPO=${DORBELL_REPO}" --build-arg "DORBELL_REF=${DORBELL_REF}"
release_app doorbell-web "${REPO_ROOT}/apps/doorbell-web"

# 4) Upload the app Target (ostree hash carried forward) -----------------------
log "uploading app Target ${TAG}/${VERSION}"
run_fiocli updates upload "$TAG" "$VERSION" "$STAGE" \
  --version "$VERSION" --name "$VERSION" \
  --hardware-id "$HARDWARE_ID" --ostree-hash "$OSTREE_HASH"

# 5) Rollout (optional) --------------------------------------------------------
if [ -n "$ROLLOUT" ]; then
  log "creating rollout for ${VERSION}"
  # This server version requires create-rollout to name --groups or --uuids (no
  # implicit "all"). "--rollout all" -> every currently-enrolled device by UUID;
  # anything else -> that comma-separated group list.
  if [ "$ROLLOUT" = "all" ]; then
    UUIDS="$(all_device_uuids)"
    if [ -z "$UUIDS" ]; then
      warn "no devices enrolled yet — nothing to roll out to. The Target is published on ${TAG}; re-run with --rollout all once a board self-enrolls (or roll out to its UUID/group then)."
    else
      run_fiocli updates create-rollout "$VERSION" "app-${VERSION}" --uuids "$UUIDS"
    fi
  else
    run_fiocli updates create-rollout "$VERSION" "app-${VERSION}" --groups "$ROLLOUT"
  fi
else
  info "no --rollout: Target uploaded but not rolled out"
fi

log "app release ${VERSION} complete"
[ "$DRY_RUN" = 1 ] && info "(dry-run — nothing was built, pushed, or uploaded)"
