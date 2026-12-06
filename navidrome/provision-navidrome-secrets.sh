#!/usr/bin/env bash
set -euo pipefail

## Provision navidrome/.env.secret (gitignored, 0600) from Bitwarden — the
## Storage Share app token for the MUSIC share + the rclone webdav remote the
## container entrypoint mounts. Mirrors backup/provision-backup-secrets.sh
## (Bitwarden -> gitignored env, 0600, obscured rclone pass).
##
## Unlock Bitwarden CLI first (example):
# bw login
# export BW_SESSION=$(bw unlock --raw)
#
## Run from the navidrome directory on the server.
##
## Inputs:
##   nextcloud-music-app-token   -> the DAV app token (env override
##                                  NEXTCLOUD_MUSIC_APP_TOKEN). CANNOT be
##                                  generated — create it in the Storage Share
##                                  web UI (Settings -> Security -> Devices &
##                                  sessions / tokens) for the DAV user.
##
## Non-secret literals (env overrides for testing; placeholders fail closed):
##   NEXTCLOUD_HOST        the Storage Share host, e.g. cloud-XXXXXXXX.hbts.net
##                         (same instance as the backup pipeline)
##   NEXTCLOUD_USER        the DAV user that owns the music share
##   NEXTCLOUD_MUSIC_PATH  the folder inside the DAV home holding the library
##                         (e.g. Musik)
##
## Rendered keys:
##   RCLONE_CONFIG_MUSIC_TYPE / _VENDOR / _URL / _USER / _PASS
##                       the webdav remote configured ENTIRELY via env vars
##                       (rclone's env-var remote config — no rclone.conf;
##                       the entrypoint passes --config /dev/null). _PASS is
##                       the rclone-OBSCURED form of the token (rclone
##                       decrypts the pass parameter; plaintext fails — see
##                       backup/provision-backup-secrets.sh); rclone obscure
##                       is reversible obfuscation, NOT encryption — the file
##                       stays 0600.
##   RCLONE_MUSIC_MOUNT_SPEC   the rclone mount spec (music:<path>) the
##                       entrypoint mounts at /music. Deliberately NOT
##                       ND_-prefixed: Navidrome logs warnings for unknown
##                       ND_* config keys.
##   RCLONE_MUSIC_CACHE_MAX_SIZE  VFS cache cap (full mode, LRU) on
##                       /srv/cache/navidrome (the dedicated cache disk).
##
## Env is baked in at container creation: changes need
## `podman-compose up -d --force-recreate` in this dir, not a unit restart.

cd "$(dirname "$(readlink -f "$0")")"

umask 077
ENV_FILE=".env.secret"

NEXTCLOUD_HOST="${NEXTCLOUD_HOST:-}"
NEXTCLOUD_USER="${NEXTCLOUD_USER:-}"
NEXTCLOUD_MUSIC_PATH="${NEXTCLOUD_MUSIC_PATH:-}"

command -v bw >/dev/null || { echo "[ERR] bw (Bitwarden CLI) not found — see docs/host-setup.md"; exit 1; }
grep -q '"unlocked"' <<<"$(bw status)" || { echo "[ERR] Bitwarden not unlocked — export BW_SESSION=\"\$(bw unlock --raw)\""; exit 1; }
# rclone renders the webdav remote's pass from the OBSCURED token form —
# backup/install-rclone.sh must have run first (same host binary).
command -v rclone >/dev/null || { echo "[ERR] rclone not found — run ../backup/install-rclone.sh first (the RCLONE_CONFIG_MUSIC_PASS value must be rclone-obscured)"; exit 1; }

[ -n "${NEXTCLOUD_HOST}" ] || { echo "[ERR] NEXTCLOUD_HOST not set (e.g. NEXTCLOUD_HOST=cloud-XXXXXXXX.hbts.net" >&2; echo "      ./provision-navidrome-secrets.sh) — the Storage Share host from the web UI." >&2; exit 1; }
[ -n "${NEXTCLOUD_USER}" ] || { echo "[ERR] NEXTCLOUD_USER not set (the DAV user that owns the music share)" >&2; exit 1; }
[ -n "${NEXTCLOUD_MUSIC_PATH}" ] || { echo "[ERR] NEXTCLOUD_MUSIC_PATH not set (the library folder inside the DAV home, e.g. NEXTCLOUD_MUSIC_PATH=Musik)" >&2; exit 1; }

# resolve_required <item> <field> <env-override> — a field that CANNOT be
# generated (created in the Storage Share web UI). Fail closed with the hint.
resolve_required() {
  local item="$1" field="$2" override="${3:-}" value
  if [ -n "${override}" ]; then printf '%s' "${override}"; return; fi
  value="$(bw get "${field}" "${item}" 2>/dev/null || true)"
  [ -n "${value}" ] || { echo "[ERR] Bitwarden item '${item}' (${field} field) not found —" >&2; echo "      create the app token in the Storage Share web UI first (docs/services.md)." >&2; exit 1; }
  echo "[*] ${item} (${field}): fetched from Bitwarden" >&2
  printf '%s' "${value}"
}

echo "[*] Provisioning navidrome secrets -> ${ENV_FILE}"
NEXTCLOUD_MUSIC_APP_TOKEN_VALUE="$(resolve_required nextcloud-music-app-token password "${NEXTCLOUD_MUSIC_APP_TOKEN:-}")"

[ -n "${NEXTCLOUD_MUSIC_APP_TOKEN_VALUE}" ] || { echo "[ERR] Empty nextcloud-music-app-token"; exit 1; }

# rclone's env-var config decrypts the pass parameter — render the obscured
# form (reversible obfuscation, fixed key; plaintext fails the decrypt).
# The token goes in on STDIN (`-`): as an argv it would be world-readable in
# /proc/<pid>/cmdline for the process lifetime.
RCLONE_PASS_OBSCURED="$(printf '%s' "${NEXTCLOUD_MUSIC_APP_TOKEN_VALUE}" | rclone obscure -)"

# strip a trailing slash from the mount path (music:Musik/ -> music:Musik)
MUSIC_PATH="${NEXTCLOUD_MUSIC_PATH%/}"

{
  printf 'RCLONE_CONFIG_MUSIC_TYPE=webdav\n'
  printf 'RCLONE_CONFIG_MUSIC_VENDOR=nextcloud\n'
  printf 'RCLONE_CONFIG_MUSIC_URL=https://%s/remote.php/dav/files/%s\n' "${NEXTCLOUD_HOST}" "${NEXTCLOUD_USER}"
  printf 'RCLONE_CONFIG_MUSIC_USER=%s\n' "${NEXTCLOUD_USER}"
  printf 'RCLONE_CONFIG_MUSIC_PASS=%s\n' "${RCLONE_PASS_OBSCURED}"
  printf 'RCLONE_MUSIC_MOUNT_SPEC=music:%s\n' "${MUSIC_PATH}"
  printf 'RCLONE_MUSIC_CACHE_MAX_SIZE=20G\n'
} > "${ENV_FILE}.tmp"
mv -f "${ENV_FILE}.tmp" "${ENV_FILE}"
chmod 0600 "${ENV_FILE}"

echo "[+] Wrote ${ENV_FILE} (Storage Share music app token + rclone remote)."
echo "    Next: build the image (podman-compose build), then"
echo "    podman-compose up -d --force-recreate (env is baked at creation)."
