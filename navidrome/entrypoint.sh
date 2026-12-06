#!/bin/sh
# navidrome entrypoint: mount the Storage Share music library via rclone
# FUSE at /music, then run Navidrome as uid 1000 (su-exec). The container
# starts as root: the FUSE mount needs CAP_SYS_ADMIN in the container user
# namespace (rootless Podman devfuse via --device /dev/fuse), and the app
# itself refuses uid 0 (ND_ENFORCENONROOTUSER).
#
# Remote + mount spec come from .env.secret (provision-navidrome-secrets.sh):
# RCLONE_CONFIG_MUSIC_* env-var remote (no rclone.conf — --config /dev/null)
# + RCLONE_MUSIC_MOUNT_SPEC. Deliberately NOT ND_-prefixed: Navidrome logs
# warnings for unknown ND_* config keys.
#
# Supervision is portable busybox ash: NO bash, NO `wait -n` (needs busybox
# >= 1.36). If rclone dies, Navidrome is killed -> container exits ->
# restart: unless-stopped remounts.
#
# Share-down semantics: a stale/unreachable WebDAV backend answers EIO, not
# ENOENT — Navidrome starts, playback/scan log I/O errors, and NO mass-delete
# happens (mass-delete needs an EMPTY mount). A dead rclone process (bad
# remote/token config) fails fast -> visible restart loop.
set -eu

MUSIC_MOUNT="${RCLONE_MUSIC_MOUNT_SPEC:?RCLONE_MUSIC_MOUNT_SPEC not set — run ./provision-navidrome-secrets.sh}"
CACHE_MAX="${RCLONE_MUSIC_CACHE_MAX_SIZE:-20G}"

# --read-only: Navidrome 0.5x+ can write tags/lyrics (.lrc) to files and
# --vfs-cache-mode full would silently commit them to the share — enforce
# the read-only posture at the mount.
# --vfs-read-chunk-size 1M (growing to 64M on sequential playback reads):
# a scan opens every file for tags/cover art; 32M chunks would download
# ~the whole library on the first scan, 1M chunks cost ~1 MB/file.
rclone mount "${MUSIC_MOUNT}" /music \
  --config /dev/null \
  --read-only \
  --allow-non-empty \
  --vfs-cache-mode full \
  --vfs-cache-max-size "${CACHE_MAX}" \
  --vfs-cache-max-age 168h \
  --cache-dir /cache \
  --vfs-read-chunk-size 1M \
  --vfs-read-chunk-size-limit 64M \
  --fast-list \
  --dir-cache-time 24h \
  --tpslimit 10 --tpslimit-burst 20 \
  --transfers 4 --checkers 4 \
  --timeout 60s --contimeout 30s \
  --allow-other --dir-perms 0755 --file-perms 0644 --umask 022 \
  --log-level INFO &
RCLONE_PID=$!

# Readiness: /music must answer within ~60 s. EIO is tolerated (see header);
# a dead rclone process fails fast.
i=0
while [ "$i" -lt 60 ]; do
  if ! kill -0 "$RCLONE_PID" 2>/dev/null; then
    echo "[ERR] rclone mount exited before /music became ready (bad remote/token?)" >&2
    exit 1
  fi
  ls /music >/dev/null 2>&1 && break
  i=$((i + 1))
  sleep 1
done
[ "$i" -lt 60 ] || echo "[!] /music not readable after 60 s (share unreachable?) — starting anyway" >&2

su-exec 1000:1000 /app/navidrome "$@" &
NAVIDROME_PID=$!

trap 'kill "$RCLONE_PID" "$NAVIDROME_PID" 2>/dev/null; exit 0' TERM INT

# If rclone dies, take Navidrome down with it (the mount is its filesystem).
while kill -0 "$RCLONE_PID" 2>/dev/null; do
  if ! kill -0 "$NAVIDROME_PID" 2>/dev/null; then
    set +e
    wait "$NAVIDROME_PID"
    navidrome_status=$?
    set -e
    kill "$RCLONE_PID" 2>/dev/null || true
    # Normalize 0 -> 1: podman's restart policy IGNORES clean exits, so an
    # exit-0 here means "Navidrome died, nobody restarts it" (verified in the
    # rclone-death drill 2026-12-06: container Exited(0), unit dead).
    [ "$navidrome_status" -eq 0 ] && navidrome_status=1
    exit "$navidrome_status"
  fi
  sleep 5
done
echo "[!] rclone mount died — stopping Navidrome" >&2
kill "$NAVIDROME_PID" 2>/dev/null || true
wait "$NAVIDROME_PID" 2>/dev/null || true
exit 1
