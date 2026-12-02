# fioserver — the Foundries update-server, built from source and run under Compose.
#
# The upstream repo ships a Go binary (and a dev-shell), not an image. We build it
# ourselves from a pinned ref so your OTA back end is reproducible and auditable —
# you are holding the signing keys, so you want to know exactly what binary mints
# them. git-lfs is needed at runtime for the web UI's assets.
#
# Pin UPDATE_SERVER_REF to a release tag/commit for a reproducible server.
# update-server's go.mod tracks a recent Go (>= 1.27.3 as of this writing). Pin a
# build base that satisfies it, and set GOTOOLCHAIN=auto so Go transparently
# fetches the exact toolchain the module asks for if upstream bumps it again.
#
# Why a commit and not `main` or a tag: the Target-upload route must accept a
# multi-hundred-MB OS tarball. Commit e42bf58 (Nov 2025) switched that route from
# echo's default Decompress() (a small cap -> HTTP 413 at ~70 MB) to
# DecompressWithConfig{MaxDecompressedSize: MaxUpdateTarballTotalDiskSize} (32 GB).
# `main` is a moving target (and a cached clone layer silently pins you to whatever
# it was first fetched at); release v1.0-rc3 predates e42bf58. 0f94300 is the main
# HEAD that includes the fix. Bump deliberately, never to a floating ref.
FROM golang:1.27-bookworm AS build
ENV GOTOOLCHAIN=auto
ARG UPDATE_SERVER_REPO=https://github.com/foundriesio/update-server
ARG UPDATE_SERVER_REF=0f94300
RUN apt-get update && apt-get install -y --no-install-recommends git git-lfs && \
    git lfs install && \
    git clone "$UPDATE_SERVER_REPO" /src && \
    git -C /src checkout "$UPDATE_SERVER_REF" && \
    git -C /src lfs pull
WORKDIR /src
# The admin CLI lives at cmd/cli upstream (older trees called it cmd/fiocli); we
# install it as `fiocli`, which the release scripts invoke to upload/sign Targets.
RUN CGO_ENABLED=1 go build -o /out/fioserver github.com/foundriesio/update-server/cmd/server && \
    CGO_ENABLED=1 go build -o /out/fiocli   github.com/foundriesio/update-server/cmd/cli

# composectl — the same tool the device's aktualizr-lite uses to assemble compose
# apps into OCI content. release-app.sh runs it (publish + pull) to bundle app
# content INTO a Target, so the device never pulls from a registry. Built from the
# pinned composeapp ref for the same auditability reason as the server itself.
# NB: the `publish` subcommand is gated behind the `publish` Go build tag
# (cmd/composectl/cmd/publish.go: //go:build publish; upstream Makefile builds
# with `-tags publish`). Without the tag composectl is the device-side runtime
# only (install/run/pull/ps) and release-app.sh dies with
# `unknown command "publish" for "composectl"`. Build WITH the tag.
ARG COMPOSEAPP_REPO=https://github.com/foundriesio/composeapp
# Pin a concrete commit, not `main`: the localhost-registry patch below rewrites a
# specific line of pkg/compose/resolver.go, so the target must be stable (and a
# cached clone layer would silently pin a stale `main` anyway). fbf4a64 = composeapp
# main HEAD on 2026-12-01.
ARG COMPOSEAPP_REF=fbf4a6416f9d94d44ca6ba5fd90da38c99cdcc02
RUN git clone "$COMPOSEAPP_REPO" /composeapp && \
    git -C /composeapp checkout "$COMPOSEAPP_REF"
WORKDIR /composeapp
# composectl's PULL path builds its registry resolver with
# docker.ConfigureDefaultRegistries() and no plain-HTTP option (pkg/compose/
# resolver.go). Unlike the docker daemon and buildx — which auto-treat localhost as
# an insecure (HTTP) registry — containerd's resolver dials every host over HTTPS,
# so `composectl pull` from the localhost:5000 scratch registry dies with
# `http: server gave HTTP response to HTTPS client`. (publish works only because it
# resolves images through docker's own registry service, which DOES auto-mark
# localhost insecure.) Wire the canonical containerd knob
# docker.WithPlainHTTP(docker.MatchLocalhost) — shipped in containerd v1.7.15, which
# composeapp already depends on — so pull treats localhost exactly like the rest of
# the toolchain. This only ever affects loopback; the scratch registry is
# build-box-local and never device-facing. The grep asserts the patch landed, so a
# future ref bump that moves the line fails the build loudly instead of silently
# reverting to HTTPS.
RUN sed -i 's|\(\s*\)docker\.WithClient(client),|\1docker.WithClient(client),\n\1docker.WithPlainHTTP(docker.MatchLocalhost),|' pkg/compose/resolver.go && \
    grep -q "docker.WithPlainHTTP(docker.MatchLocalhost)" pkg/compose/resolver.go
RUN CGO_ENABLED=0 go build -tags publish -o /out/composectl ./cmd/composectl

FROM debian:bookworm-slim
# skopeo backs composectl's registry copies; git-lfs serves the web UI assets.
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates git-lfs skopeo && \
    rm -rf /var/lib/apt/lists/*
COPY --from=build /out/fioserver   /usr/local/bin/fioserver
COPY --from=build /out/fiocli      /usr/local/bin/fiocli
COPY --from=build /out/composectl  /usr/local/bin/composectl
# The datadir is the crown jewels: TUF keys + mTLS PKI root. Persist it on a
# host volume (compose), back it up, and NEVER commit it. See docs/04.
VOLUME ["/var/local/datadir"]
EXPOSE 8080 8443
# --datadir is baked in so `docker compose run --rm fioserver devserver-init …`
# and the serve service both inherit it.
ENTRYPOINT ["/usr/local/bin/fioserver", "--datadir=/var/local/datadir"]
CMD ["serve"]
