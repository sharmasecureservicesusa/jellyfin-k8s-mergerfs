# syntax=docker/dockerfile:1
# Build from the repository root:
#   docker build -f docker/storage/Dockerfile -t jellyfin-storage .
#
# All version pins, URLs and checksums live in ARGs so they can be bumped in
# one place. Every downloaded artifact is verified with sha256sum -c.

ARG ALPINE_VERSION=3.21
ARG RCLONE_VERSION=1.76.1
ARG TELDRIVE_VERSION=1.76.1
ARG MERGERFS_VERSION=2.42.0
ARG TELDRIVE_ZIP_URL=https://github.com/tgdrive/rclone/releases/download/v1.76.1/rclone-v1.76.1-linux-amd64.zip
ARG TELDRIVE_ZIP_SHA256=37aae7e377518a2a68e2ccdd67a5d59342b06724e37abb5b4556097a403f28f6
ARG TELDRIVE_ZIP_BINARY=rclone-v1.76.1-linux-amd64/rclone
ARG MERGERFS_TAR_URL=https://github.com/trapexit/mergerfs/releases/download/2.42.0/mergerfs-2.42.0-static-linux_amd64.tar.gz
ARG MERGERFS_TAR_SHA256=0cf8692e1687c8a1140c714966c6f5f4b498a1537f1a0bef5665082ecb35fc12

FROM rclone/rclone:${RCLONE_VERSION} AS rclone

FROM alpine:${ALPINE_VERSION} AS teldrive-builder
ARG TELDRIVE_ZIP_URL
ARG TELDRIVE_ZIP_SHA256
ARG TELDRIVE_ZIP_BINARY
SHELL ["/bin/ash", "-o", "pipefail", "-c"]
# Reason: builder tools come from the exact alpine:3.21 tag; apk version pins
# expire whenever the Alpine mirror indexes a patch release.
# hadolint ignore=DL3018
RUN apk add --no-cache ca-certificates unzip wget \
    && wget -q -O /tmp/rclone-teldrive.zip "${TELDRIVE_ZIP_URL}" \
    && echo "${TELDRIVE_ZIP_SHA256}  /tmp/rclone-teldrive.zip" | sha256sum -c - \
    && unzip -p /tmp/rclone-teldrive.zip "${TELDRIVE_ZIP_BINARY}" > /usr/local/bin/rclone-teldrive \
    && chmod 0755 /usr/local/bin/rclone-teldrive \
    && rm -f /tmp/rclone-teldrive.zip

FROM alpine:${ALPINE_VERSION} AS mergerfs-builder
ARG MERGERFS_TAR_URL
ARG MERGERFS_TAR_SHA256
SHELL ["/bin/ash", "-o", "pipefail", "-c"]
# Reason: same exact-tag alpine:3.21 base as the teldrive builder above.
# hadolint ignore=DL3018
RUN apk add --no-cache ca-certificates wget \
    && wget -q -O /tmp/mergerfs.tar.gz "${MERGERFS_TAR_URL}" \
    && echo "${MERGERFS_TAR_SHA256}  /tmp/mergerfs.tar.gz" | sha256sum -c - \
    && mkdir -p /tmp/mergerfs \
    && tar -xzf /tmp/mergerfs.tar.gz -C /tmp/mergerfs usr/local/bin/mergerfs \
    && chmod 0755 /tmp/mergerfs/usr/local/bin/mergerfs \
    && rm -f /tmp/mergerfs.tar.gz

FROM alpine:${ALPINE_VERSION} AS final
# Reason: packages are supplied by the exact alpine:3.21 tag, and version pins
# break as soon as the Alpine mirror drops a superseded package build.
# hadolint ignore=DL3018
RUN apk add --no-cache fuse3 ca-certificates tzdata wget

COPY --from=rclone /usr/local/bin/rclone /usr/local/bin/rclone
COPY --from=teldrive-builder /usr/local/bin/rclone-teldrive /usr/local/bin/rclone-teldrive
COPY --from=mergerfs-builder /tmp/mergerfs/usr/local/bin/mergerfs /usr/local/bin/mergerfs
COPY docker/storage/entrypoint.sh /usr/local/bin/entrypoint.sh
COPY docker/storage/healthcheck.sh /usr/local/bin/healthcheck.sh
RUN chmod 0755 /usr/local/bin/rclone /usr/local/bin/rclone-teldrive \
    /usr/local/bin/mergerfs /usr/local/bin/entrypoint.sh /usr/local/bin/healthcheck.sh

LABEL org.opencontainers.image.title="jellyfin-k8s-mergerfs storage" \
      org.opencontainers.image.description="rclone, tgdrive/rclone and mergerfs storage sidecar for Jellyfin" \
      org.opencontainers.image.source="https://github.com/sharmasecureservicesusa/jellyfin-k8s-mergerfs" \
      org.opencontainers.image.version="1.76.1-rclone-teldrive-2.42.0-mergerfs" \
      org.opencontainers.image.base.name="docker.io/library/alpine:3.21"

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
