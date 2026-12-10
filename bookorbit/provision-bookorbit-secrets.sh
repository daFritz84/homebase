#!/usr/bin/env bash
set -euo pipefail

## Provision bookorbit secrets into .env.secret from Bitwarden.
## Unlock Bitwarden CLI first (example):
# bw login
# export BW_SESSION=$(bw unlock --raw)
#
# Run from the bookorbit directory — compose.yaml references .env.secret
# relative to the project directory.
#
# Each key is read from the password field of a Bitwarden item:
#   bookorbit-postgres-password   -> POSTGRES_PASSWORD
#   bookorbit-jwt-secret          -> JWT_SECRET
#   bookorbit-setup-token         -> SETUP_BOOTSTRAP_TOKEN
#   nextcloud-books-app-token     -> NEXTCLOUD_BOOKS_APP_TOKEN (+ the rclone
#                                    books: remote keys) — CANNOT be generated:
#                                    create the app token in the Storage Share
#                                    web UI (the PERSONAL user — the backup
#                                    token's DAV user cannot read personal
#                                    files) and save it under this name.
#
# The books: remote (env-var config, the backup/provision-backup-secrets.sh
# pattern) drives sync-books-to-share.sh — the one-way /srv/books ->
# Share Sync/Books mirror (docs/services.md "Books volume"). Inputs come from
# the environment: NEXTCLOUD_HOST (e.g. cloud-XXXXXXXX.hbts.net) and
# NEXTCLOUD_BOOKS_USER (the personal DAV user). The rendered RCLONE_CONFIG_*
# keys ride into the app container via env_file — the app ignores them; the
# token is obscured (rclone's reversible obfuscation), the file is 0600.
#
# Missing items are generated and printed on stderr — save them to Bitwarden
# under the same names before the next run. Generated values are hex
# (openssl rand -hex 32, upstream recommendation).
#
# SETUP_BOOTSTRAP_TOKEN gates the one-time setup wizard (first browser visit
# to https://bookorbit.sseifried.link) — keep it in Bitwarden afterwards.
# JWT_SECRET rotation invalidates all sessions (every user logged out).
# POSTGRES_PASSWORD changes need `podman-compose up -d --force-recreate`
# AND an ALTER USER in the running DB (the postgres image only applies the
# password on first init of an empty data dir).
#
# The OIDC provider is configured IN-APP (Settings > OIDC/SSO): paste the RAW
# value of the Bitwarden item authelia-oidc-bookorbit-secret (provisioned by
# ../authelia/provision-authelia-secrets.sh, client_id `bookorbit`) into the
# provider form there — it never lives in this file.

command -v bw >/dev/null || { echo "[ERR] bw (Bitwarden CLI) not found — see docs/host-setup.md"; exit 1; }
grep -q '"unlocked"' < <(bw status) || { echo "[ERR] Bitwarden session not unlocked — export BW_SESSION=\"\$(bw unlock --raw)\""; exit 1; }
# rclone lives in ~/.local/bin (backup/install-rclone.sh) — needed to obscure
# the app token; systemd user units have that PATH, a bare ssh shell does not.
PATH="${HOME}/.local/bin:${PATH}"
command -v rclone >/dev/null || { echo "[ERR] rclone not found — run ../backup/install-rclone.sh first (RCLONE_CONFIG_BOOKS_PASS must be rclone-obscured)"; exit 1; }

# --- CONFIG: target env file (gitignored) ---
ENV_FILE=".env.secret"

# Storage Share coordinates for the books: remote (env inputs, no secrets)
NEXTCLOUD_HOST="${NEXTCLOUD_HOST:-}"
NEXTCLOUD_BOOKS_USER="${NEXTCLOUD_BOOKS_USER:-}"
[ -n "${NEXTCLOUD_HOST}" ] || { echo "[ERR] NEXTCLOUD_HOST not set (e.g. NEXTCLOUD_HOST=cloud-XXXXXXXX.hbts.net" >&2; echo "      NEXTCLOUD_BOOKS_USER=<dav-user> ./provision-bookorbit-secrets.sh) — the Storage Share host from the web UI." >&2; exit 1; }
[ -n "${NEXTCLOUD_BOOKS_USER}" ] || { echo "[ERR] NEXTCLOUD_BOOKS_USER not set (the PERSONAL DAV user owning Sync/Books)" >&2; exit 1; }

# Secrets -> owner-only from the start (tmp file included)
umask 077

gen() { openssl rand -hex 32; }

# resolve <item> — fetch the Bitwarden password field; generate + print a save
# hint if the item does not exist. Progress on stderr, value on stdout.
resolve() {
  local item="$1" value
  value="$(bw get password "${item}" 2>/dev/null || true)"
  if [ -n "${value}" ]; then
    echo "[*] ${item}: fetched from Bitwarden" >&2
  else
    value="$(gen)"
    echo "[!] ${item}: not in Bitwarden — generated. Save it as a Bitwarden" >&2
    echo "    item named '${item}' (password field) before the next run:" >&2
    echo "    ${value}" >&2
  fi
  printf '%s' "${value}"
}

# resolve_required <item> <field> <env-override> — a field that CANNOT be
# generated (the app token is created in the Storage Share web UI). Fail
# closed with the hint (the backup provisioner's pattern).
resolve_required() {
  local item="$1" field="$2" override="${3:-}" value
  if [ -n "${override}" ]; then printf '%s' "${override}"; return; fi
  value="$(bw get "${field}" "${item}" 2>/dev/null || true)"
  [ -n "${value}" ] || { echo "[ERR] Bitwarden item '${item}' (${field} field) not found —" >&2; echo "      create the app token in the Storage Share web UI (personal user) first," >&2; echo "      then save it as a Bitwarden item named '${item}'." >&2; exit 1; }
  echo "[*] ${item} (${field}): fetched from Bitwarden" >&2
  printf '%s' "${value}"
}

echo "[*] Provisioning bookorbit secrets -> ${ENV_FILE}"
POSTGRES_PASSWORD="$(resolve bookorbit-postgres-password)"
JWT_SECRET="$(resolve bookorbit-jwt-secret)"
SETUP_BOOTSTRAP_TOKEN="$(resolve bookorbit-setup-token)"
BOOKS_APP_TOKEN="$(resolve_required nextcloud-books-app-token password "${NEXTCLOUD_BOOKS_APP_TOKEN:-}")"

# rclone's env-var config decrypts the pass parameter — render the obscured
# form. The token goes in on STDIN (`-`): as argv it would be world-readable
# in /proc/<pid>/cmdline for the process lifetime.
BOOKS_PASS_OBSCURED="$(printf '%s' "${BOOKS_APP_TOKEN}" | rclone obscure -)"

# Basic sanity checks
[ -n "${POSTGRES_PASSWORD}" ] || { echo "[ERR] Empty POSTGRES_PASSWORD"; exit 1; }
[ -n "${JWT_SECRET}" ] || { echo "[ERR] Empty JWT_SECRET"; exit 1; }
[ -n "${SETUP_BOOTSTRAP_TOKEN}" ] || { echo "[ERR] Empty SETUP_BOOTSTRAP_TOKEN"; exit 1; }

# Write env file atomically (secrets -> owner-only). Re-running is idempotent
# as long as the keys live in Bitwarden; new/changed keys need
# `podman-compose up -d --force-recreate` (env is baked in at container
# creation, a unit restart does NOT re-read it).
{
  printf 'POSTGRES_PASSWORD=%s\n' "${POSTGRES_PASSWORD}"
  printf 'JWT_SECRET=%s\n' "${JWT_SECRET}"
  printf 'SETUP_BOOTSTRAP_TOKEN=%s\n' "${SETUP_BOOTSTRAP_TOKEN}"
  printf 'RCLONE_CONFIG_BOOKS_TYPE=webdav\n'
  printf 'RCLONE_CONFIG_BOOKS_VENDOR=nextcloud\n'
  printf 'RCLONE_CONFIG_BOOKS_URL=https://%s/remote.php/dav/files/%s\n' "${NEXTCLOUD_HOST}" "${NEXTCLOUD_BOOKS_USER}"
  printf 'RCLONE_CONFIG_BOOKS_USER=%s\n' "${NEXTCLOUD_BOOKS_USER}"
  printf 'RCLONE_CONFIG_BOOKS_PASS=%s\n' "${BOOKS_PASS_OBSCURED}"
  printf 'NEXTCLOUD_BOOKS_WEBDAV_URL=https://%s/remote.php/dav/files/%s\n' "${NEXTCLOUD_HOST}" "${NEXTCLOUD_BOOKS_USER}"
  printf 'NEXTCLOUD_BOOKS_USER=%s\n' "${NEXTCLOUD_BOOKS_USER}"
  printf 'NEXTCLOUD_BOOKS_APP_TOKEN=%s\n' "${BOOKS_APP_TOKEN}"
} > "${ENV_FILE}.tmp"
mv -f "${ENV_FILE}.tmp" "${ENV_FILE}"
chmod 0600 "${ENV_FILE}"
echo "[+] Wrote ${ENV_FILE}"

echo
echo "[✓] bookorbit secrets provisioned."
echo "    If keys were generated above, save them to Bitwarden now —"
echo "    SETUP_BOOTSTRAP_TOKEN gates the one-time setup wizard (keep it in"
echo "    the vault), JWT_SECRET rotation invalidates all sessions."
echo "    The OIDC client secret is NOT here: paste the RAW value of the"
echo "    Bitwarden item authelia-oidc-bookorbit-secret into BookOrbit's"
echo "    Settings > OIDC/SSO provider form (client_id bookorbit)."
echo "    The books: remote (Sync/Books mirror) needs the Bitwarden item"
echo "    nextcloud-books-app-token — create it in the Storage Share web UI"
echo "    (personal user) before running this script."
