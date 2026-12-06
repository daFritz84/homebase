# navidrome + rclone: the music library lives on the Hetzner Storage Share
# (Nextcloud WebDAV) and is mounted INSIDE the container via rclone FUSE
# (rootless Podman cannot reach a host-side FUSE mount — the FUSE connection
# is bound to the mounting user namespace; docs/services.md "Music volume").
# Multi-stage (caddy doctrine): the rclone binary is downloaded and sha256-
# verified against the release SHA256SUMS (fail closed — the
# backup/install-rclone.sh pattern), then dropped into the upstream runtime
# image. No build tooling in the runtime image.
# Single version pin: bump RCLONE_VERSION here and the compose image tag
# together. su-exec: the entrypoint mounts FUSE as container root (needs
# CAP_SYS_ADMIN in the container userns), then drops to 1000:1000 for
# Navidrome (ND_ENFORCENONROOTUSER). user_allow_other: the mounter is root,
# Navidrome reads the mount as uid 1000.
ARG RCLONE_VERSION=1.76.0
FROM alpine:3.22 AS rclone
ARG RCLONE_VERSION
SHELL ["/bin/ash", "-o", "pipefail", "-c"]
# DL3018: versions are pinned by the base image (alpine:3.22) and the
# rclone binary is sha256-verified against the release SHA256SUMS below.
# hadolint ignore=DL3018
RUN apk add --no-cache curl unzip ca-certificates && \
    curl -fsSL --retry 5 --retry-delay 2 --retry-all-errors \
      "https://github.com/rclone/rclone/releases/download/v${RCLONE_VERSION}/rclone-v${RCLONE_VERSION}-linux-amd64.zip" \
      -o /tmp/rclone.zip && \
    curl -fsSL --retry 5 --retry-delay 2 --retry-all-errors \
      "https://github.com/rclone/rclone/releases/download/v${RCLONE_VERSION}/SHA256SUMS" \
      -o /tmp/SHA256SUMS && \
    expected="$(grep " rclone-v${RCLONE_VERSION}-linux-amd64.zip\$" /tmp/SHA256SUMS | awk '{print $1}')" && \
    [ -n "${expected}" ] && \
    printf '%s  /tmp/rclone.zip\n' "${expected}" | sha256sum -c - && \
    unzip -j -q /tmp/rclone.zip "rclone-v${RCLONE_VERSION}-linux-amd64/rclone" -d /usr/local/bin && \
    chmod 0755 /usr/local/bin/rclone && \
    rm -f /tmp/rclone.zip /tmp/SHA256SUMS

FROM navidrome/navidrome:0.64.2
COPY --from=rclone /usr/local/bin/rclone /usr/local/bin/rclone
# DL3018: pinned by the base image (navidrome:0.64.2, alpine 3.22 repo snapshot).
# hadolint ignore=DL3018
RUN apk add --no-cache su-exec fuse3 && \
    echo user_allow_other >> /etc/fuse.conf
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh
# The base image CMD (launch) is kept — the Navidrome CLI requires the
# `launch` subcommand; the entrypoint passes "$@" through to the app.
ENTRYPOINT ["/entrypoint.sh"]
