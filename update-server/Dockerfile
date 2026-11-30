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
FROM golang:1.27-bookworm AS build
ENV GOTOOLCHAIN=auto
ARG UPDATE_SERVER_REPO=https://github.com/foundriesio/update-server
ARG UPDATE_SERVER_REF=main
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
ARG COMPOSEAPP_REPO=https://github.com/foundriesio/composeapp
ARG COMPOSEAPP_REF=main
RUN git clone "$COMPOSEAPP_REPO" /composeapp && \
    git -C /composeapp checkout "$COMPOSEAPP_REF"
WORKDIR /composeapp
RUN CGO_ENABLED=0 go build -o /out/composectl ./cmd/composectl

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
