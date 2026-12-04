#!/usr/bin/env bash
set -euo pipefail

## Provision authelia secrets into .env.secret from Bitwarden.
## Unlock Bitwarden CLI first (example):
# bw login
# export BW_SESSION=$(bw unlock --raw)
#
# Run from the authelia directory — compose.yaml references .env.secret
# relative to the project directory.
#
# Each key is read from the password field of a Bitwarden item:
#   authelia-session-secret         -> AUTHELIA_SESSION_SECRET
#   authelia-storage-secret         -> AUTHELIA_STORAGE_ENCRYPTION_KEY
#   authelia-oidc-hmac-secret       -> AUTHELIA_IDENTITY_PROVIDERS_OIDC_HMAC_SECRET
#   authelia-ldap-admin-password    -> AUTHELIA_AUTHENTICATION_BACKEND_LDAP_PASSWORD
#                                    + LDAP_ADMIN_PASSWORD (same value)
#
# (No JWT secret: Authelia 4.38+ removed the top-level jwt_secret; the only
# remaining JWT secret is for password reset, which is disabled here.)
#
# Missing items are generated and printed on stderr — save them to Bitwarden
# under the same names before the next run.
#
# The OIDC client secrets for Homepage (item: authelia-oidc-homepage-secret),
# Home Assistant (item: authelia-oidc-homeassistant-secret), Wanderer (item:
# authelia-oidc-wanderer-secret), Cloudflare Access (item:
# authelia-oidc-cloudflare-secret), Stirling PDF (item:
# authelia-oidc-stirling-pdf-secret) and BookOrbit (item:
# authelia-oidc-bookorbit-secret) and Grafana (item:
# authelia-oidc-grafana-secret) and Jellyfin (item:
# authelia-oidc-jellyfin-secret) are fetched/generated and argon2-hashed
# via the authelia image: the digests go into .env.secret as
# HOMEPAGE_OIDC_CLIENT_SECRET_HASH / HA_OIDC_CLIENT_SECRET_HASH /
# WANDERER_OIDC_CLIENT_SECRET_HASH / CLOUDFLARE_OIDC_CLIENT_SECRET_HASH /
# STIRLING_OIDC_CLIENT_SECRET_HASH / BOOKORBIT_OIDC_CLIENT_SECRET_HASH /
# GRAFANA_OIDC_CLIENT_SECRET_HASH / JELLYFIN_OIDC_CLIENT_SECRET_HASH
# (injected into configuration.yml by the template filter — the committed
# file keeps its placeholders), the RAW
# values are printed for homepage/.env as HOMEPAGE_OIDC_CLIENT_SECRET, for
# homeassistant/config/secrets.yaml as ha_oidc_client_secret (gitignored —
# never commit), for the PocketBase admin UI (Wanderer SSO), for the
# Cloudflare Access OIDC IdP form (dashboard) as the client secret, for
# stirling-pdf/.env.secret as SECURITY_OAUTH2_CLIENTSECRET (fetched from the
# same Bitwarden item by provision-stirling-pdf-secrets.sh), and for
# BookOrbit's Settings > OIDC/SSO provider form (in-app config, client_id
# bookorbit — the RAW value is pasted there, never stored in a file), and for
# Grafana (client_id grafana) the RAW value lands in monitoring/.env.secret as
# GF_AUTH_GENERIC_OAUTH_CLIENT_SECRET via provision-monitoring-secrets.sh (same
# Bitwarden item authelia-oidc-grafana-secret — keep it hex), and
# for the Jellyfin SSO-Auth plugin provider form (Dashboard -> Plugins ->
# SSO-Auth -> Settings -> Add provider, client_id jellyfin — the RAW value is
# pasted there, never stored in a file). The Jellyfin secret MUST be hex
# (openssl rand -hex 32 — no +, /, =): the SSO-Auth plugin form-encodes the
# client_secret and sends + literally, which Authelia decodes as a space ->
# invalid_client. Keep the Bitwarden item authelia-oidc-jellyfin-secret hex:
# if it is missing, resolve() generates a base64 secret (with +) that breaks
# the plugin — set the hex value in Bitwarden before running.
#
# The Authelia login password (LDIF_LOGIN_PASSWORD for uid=sseifried, for
# the LDIF userPassword) is generated once, kept in .env.secret across
# re-runs, and printed on first generation — save it to Bitwarden
# (authelia-login-password). render-ldif.sh hashes it (with
# LDAP_ADMIN_PASSWORD) into the rendered LDIF. The name avoids the AUTHELIA_
# prefix on purpose: Authelia validates every AUTHELIA_* env var as a config
# key and warns "not expected" on this.
#
# WARNING: AUTHELIA_STORAGE_ENCRYPTION_KEY encrypts 2FA secrets in the sqlite
# DB at rest. Rotating it after factors exist forces every user to re-enroll.
# Existing Bitwarden values are fetched, never regenerated.

cd "$(dirname "$(readlink -f "$0")")"

# Single source of truth for the image pin: compose.yaml. Dependabot's
# /authelia scope bumps only compose.yaml, so a pin hardcoded here (and in
# docs/services.md + config/bootstrap.ldif) would silently desync.
AUTHHELIA_IMAGE="$(awk '/^[[:space:]]*image:[[:space:]]*docker\.io\/authelia\// {print $2; exit}' compose.yaml)"
[ -n "${AUTHHELIA_IMAGE}" ] || { echo "[ERR] Cannot read the authelia image from compose.yaml — run from the authelia directory"; exit 1; }

command -v bw >/dev/null || { echo "[ERR] bw (Bitwarden CLI) not found — see docs/host-setup.md"; exit 1; }
grep -q '"unlocked"' < <(bw status) || { echo "[ERR] Bitwarden session not unlocked — export BW_SESSION=\"\$(bw unlock --raw)\""; exit 1; }

# --- CONFIG: target env file (gitignored) ---
ENV_FILE=".env.secret"

# Secrets -> owner-only from the start (tmp file included)
umask 077

gen() { openssl rand -base64 32 | tr -d '\n'; }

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

# hash_argon2 <value> — argon2id digest via the authelia image (stdout,
# "Digest: " prefix stripped). The CLI reads the password from an interactive
# tty ONLY (stdin is not supported), so the only non-interactive path is
# --password: the secret sits in the container's argv for the run's duration,
# readable via /proc/<pid>/cmdline by the owning user — acceptable on this
# single-admin host. Empty output when podman/the image is unavailable — the
# caller prints manual instructions then.
hash_argon2() {
  local value="$1" out
  out="$(podman run --rm "${AUTHHELIA_IMAGE}" authelia crypto hash generate argon2 --no-confirm --password "${value}" 2>/dev/null | tail -n 1)" || out=""
  printf '%s' "${out#Digest: }"
}

# provision_oidc_client <item> <label> <secret-var> <hash-var> — resolve the
# raw OIDC client secret from Bitwarden and argon2-hash it, assigning into
# the caller's variables via namerefs. Digest -> .env.secret (template-filter
# injection into configuration.yml), raw -> app config (printed at the end).
provision_oidc_client() {
  local item="$1" label="$2" secret_var="$3" hash_var="$4"
  local -n secret_ref="${secret_var}" hash_ref="${hash_var}"
  echo "[*] OIDC client secret (${label}):"
  secret_ref="$(resolve "${item}")"
  [ -n "${secret_ref}" ] || { echo "[ERR] Empty ${item}"; exit 1; }
  hash_ref="$(hash_argon2 "${secret_ref}")"
  if [ -z "${hash_ref}" ]; then
    echo "[!] podman/image unavailable — hash it manually, then re-run:"
    echo "    podman run --rm ${AUTHHELIA_IMAGE} authelia crypto hash generate argon2 --no-confirm --password '<secret>'"
    exit 1
  fi
}

echo "[*] Provisioning authelia secrets -> ${ENV_FILE}"
AUTHELIA_SESSION_SECRET="$(resolve authelia-session-secret)"
AUTHELIA_STORAGE_ENCRYPTION_KEY="$(resolve authelia-storage-secret)"
AUTHELIA_IDENTITY_PROVIDERS_OIDC_HMAC_SECRET="$(resolve authelia-oidc-hmac-secret)"
LDAP_ADMIN_PASSWORD="$(resolve authelia-ldap-admin-password)"
AUTHELIA_AUTHENTICATION_BACKEND_LDAP_PASSWORD="${LDAP_ADMIN_PASSWORD}"

# --- OIDC client secrets: raw values -> app configs (homepage/.env,
# homeassistant/config/secrets.yaml), argon2 digests -> .env.secret
# (template-filter injection into configuration.yml; the committed file
# keeps its placeholders) ---
provision_oidc_client authelia-oidc-homepage-secret Homepage OIDC_HOMEPAGE_SECRET OIDC_HOMEPAGE_HASH
provision_oidc_client authelia-oidc-homeassistant-secret Home-Assistant OIDC_HA_SECRET OIDC_HA_HASH
provision_oidc_client authelia-oidc-wanderer-secret Wanderer OIDC_WANDERER_SECRET OIDC_WANDERER_HASH
provision_oidc_client authelia-oidc-cloudflare-secret Cloudflare-Access OIDC_CF_SECRET OIDC_CF_HASH
provision_oidc_client authelia-oidc-stirling-pdf-secret Stirling-PDF OIDC_STIRLING_SECRET OIDC_STIRLING_HASH
provision_oidc_client authelia-oidc-bookorbit-secret BookOrbit OIDC_BOOKORBIT_SECRET OIDC_BOOKORBIT_HASH
provision_oidc_client authelia-oidc-grafana-secret Grafana OIDC_GRAFANA_SECRET OIDC_GRAFANA_HASH
provision_oidc_client authelia-oidc-jellyfin-secret Jellyfin OIDC_JELLYFIN_SECRET OIDC_JELLYFIN_HASH

# --- Authelia login passwords (LDIF userPassword): generated once, preserved
# across re-runs from the existing env file; render-ldif.sh hashes them ---
LDIF_LOGIN_PASSWORD=""
[ -f "${ENV_FILE}" ] && LDIF_LOGIN_PASSWORD="$(grep '^LDIF_LOGIN_PASSWORD=' "${ENV_FILE}" | head -n1 | cut -d= -f2- || true)"
LOGIN_PW_GENERATED=0
if [ -z "${LDIF_LOGIN_PASSWORD}" ]; then
  LDIF_LOGIN_PASSWORD="$(openssl rand -base64 18 | tr -d '\n')"
  LOGIN_PW_GENERATED=1
fi

# Basic sanity checks
[ -n "${AUTHELIA_SESSION_SECRET}" ] || { echo "[ERR] Empty AUTHELIA_SESSION_SECRET"; exit 1; }
[ -n "${AUTHELIA_STORAGE_ENCRYPTION_KEY}" ] || { echo "[ERR] Empty AUTHELIA_STORAGE_ENCRYPTION_KEY"; exit 1; }
[ -n "${AUTHELIA_IDENTITY_PROVIDERS_OIDC_HMAC_SECRET}" ] || { echo "[ERR] Empty AUTHELIA_IDENTITY_PROVIDERS_OIDC_HMAC_SECRET"; exit 1; }
[ -n "${LDAP_ADMIN_PASSWORD}" ] || { echo "[ERR] Empty LDAP_ADMIN_PASSWORD"; exit 1; }
[ -n "${LDIF_LOGIN_PASSWORD}" ] || { echo "[ERR] Empty LDIF_LOGIN_PASSWORD"; exit 1; }

# Write env file atomically (secrets -> owner-only). Re-running is idempotent
# as long as the keys live in Bitwarden; restart the stack after any change.
{
  printf 'AUTHELIA_SESSION_SECRET=%s\n' "${AUTHELIA_SESSION_SECRET}"
  printf 'AUTHELIA_STORAGE_ENCRYPTION_KEY=%s\n' "${AUTHELIA_STORAGE_ENCRYPTION_KEY}"
  printf 'AUTHELIA_IDENTITY_PROVIDERS_OIDC_HMAC_SECRET=%s\n' "${AUTHELIA_IDENTITY_PROVIDERS_OIDC_HMAC_SECRET}"
  printf 'AUTHELIA_AUTHENTICATION_BACKEND_LDAP_PASSWORD=%s\n' "${AUTHELIA_AUTHENTICATION_BACKEND_LDAP_PASSWORD}"
  printf 'LDAP_ADMIN_PASSWORD=%s\n' "${LDAP_ADMIN_PASSWORD}"
  printf 'HOMEPAGE_OIDC_CLIENT_SECRET_HASH=%s\n' "${OIDC_HOMEPAGE_HASH}"
  printf 'HA_OIDC_CLIENT_SECRET_HASH=%s\n' "${OIDC_HA_HASH}"
  printf 'WANDERER_OIDC_CLIENT_SECRET_HASH=%s\n' "${OIDC_WANDERER_HASH}"
  printf 'CLOUDFLARE_OIDC_CLIENT_SECRET_HASH=%s\n' "${OIDC_CF_HASH}"
  printf 'STIRLING_OIDC_CLIENT_SECRET_HASH=%s\n' "${OIDC_STIRLING_HASH}"
  printf 'BOOKORBIT_OIDC_CLIENT_SECRET_HASH=%s\n' "${OIDC_BOOKORBIT_HASH}"
  printf 'GRAFANA_OIDC_CLIENT_SECRET_HASH=%s\n' "${OIDC_GRAFANA_HASH}"
  printf 'JELLYFIN_OIDC_CLIENT_SECRET_HASH=%s\n' "${OIDC_JELLYFIN_HASH}"
  printf 'LDIF_LOGIN_PASSWORD=%s\n' "${LDIF_LOGIN_PASSWORD}"
} > "${ENV_FILE}.tmp"
mv -f "${ENV_FILE}.tmp" "${ENV_FILE}"
chmod 0600 "${ENV_FILE}"
echo "[+] Wrote ${ENV_FILE} (incl. OIDC client_secret digest + login password)"

echo
echo "    -> paste the RAW OIDC value as HOMEPAGE_OIDC_CLIENT_SECRET in homepage/.env:"
echo "       ${OIDC_HOMEPAGE_SECRET}"
echo "    -> paste the RAW OIDC value as ha_oidc_client_secret in"
echo "       homeassistant/config/secrets.yaml (gitignored — never commit):"
echo "       ${OIDC_HA_SECRET}"
echo "    -> paste the RAW OIDC value as the Client Secret of the Authelia"
echo "       OAuth2/OIDC provider in the PocketBase admin UI (Wanderer SSO,"
echo "       client_id wanderer):"
echo "       ${OIDC_WANDERER_SECRET}"
echo "    -> paste the RAW OIDC value as the client secret of the Authelia OIDC"
echo "       IdP in the Cloudflare Access dashboard (Access → Authentication →"
echo "       OIDC IdPs; client_id cloudflare-access):"
echo "       ${OIDC_CF_SECRET}"
echo "    -> the RAW OIDC value for Stirling PDF (client_id stirling-pdf) lands"
echo "       in stirling-pdf/.env.secret as SECURITY_OAUTH2_CLIENTSECRET via"
echo "       provision-stirling-pdf-secrets.sh (same Bitwarden item):"
echo "       ${OIDC_STIRLING_SECRET}"
echo "    -> paste the RAW OIDC value as the client secret of the Authelia OIDC"
echo "       provider in BookOrbit's Settings > OIDC/SSO form (in-app config,"
echo "       client_id bookorbit):"
echo "       ${OIDC_BOOKORBIT_SECRET}"
echo "    -> the RAW OIDC value for Grafana (client_id grafana) lands in"
echo "       monitoring/.env.secret as GF_AUTH_GENERIC_OAUTH_CLIENT_SECRET via"
echo "       provision-monitoring-secrets.sh (same Bitwarden item"
echo "       authelia-oidc-grafana-secret; keep it hex):"
echo "       ${OIDC_GRAFANA_SECRET}"
echo "    -> paste the RAW OIDC value as the OID Secret of the Authelia provider"
echo "       in the Jellyfin SSO-Auth plugin (Dashboard -> Plugins -> SSO-Auth ->"
echo "       Settings -> Add provider, client_id jellyfin; in-app config, never a file):"
echo "       ${OIDC_JELLYFIN_SECRET}"
if [ "${LOGIN_PW_GENERATED}" = 1 ]; then
  echo "    -> NEW Authelia login password — save to Bitwarden (authelia-login-password):"
  echo "       ${LDIF_LOGIN_PASSWORD}"
fi

echo
echo "[✓] authelia secrets provisioned."
echo "    If keys were generated above, save them to Bitwarden now —"
echo "    AUTHELIA_STORAGE_ENCRYPTION_KEY rotation forces 2FA re-enrollment."
echo
echo "Next steps (see docs/services.md, 'Authelia (SSO)'):"
echo "  1. Generate the OIDC signing key pair (gitignored):"
echo "     mkdir -p config/keys"
echo "     podman run --rm -v \"\$(pwd)/config/keys:/keys\" ${AUTHHELIA_IMAGE} \\"
echo "       authelia crypto pair rsa generate --bits 2048 --directory /keys \\"
echo "       --file.private-key oidc.key --file.public-key oidc.pub"
echo "  2. Render the LDIF (fills the {REPLACE_ME} hashes from .env.secret, gitignored):"
echo "     ./render-ldif.sh"
echo "  3. Validate the config offline, then podman-compose up -d and ldapadd the"
echo "     RENDERED LDIF piped from the host (docs/services.md, 'First run')."
