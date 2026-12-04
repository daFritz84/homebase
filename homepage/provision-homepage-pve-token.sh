#!/usr/bin/env bash
set -euo pipefail

## Provision the PVE API token keys into the Homepage .env (gitignored, 0600)
## from Bitwarden. Idempotent: replaces existing HOMEPAGE_VAR_PVE_TOKEN_* lines.
##
## Bitwarden item `homepage-pve-token` (Login: username = PVE API token ID
## `homepage@pam!homepage`, password = token secret). Created in the PVE UI
## with role PVEAuditor on / + Privilege Separation + an explicit API-Token
## permission — steps in docs/services.md "Hypervisor (Proxmox VE + AMT)".
##
## The keys feed the native proxmox widget + the customapi status fetch of the
## Proxmox VE card (config/services.yaml). Secrets are never printed; the PVE
## API probe prints only the HTTP status code (the host has no curl — the
## probe runs in the caddy container, the documented pattern).
##
## Run from the homepage directory on the server (BW_SESSION set, unlocked).

cd "$(dirname "$(readlink -f "$0")")"

umask 077
ENV_FILE=".env"
[ -f "${ENV_FILE}" ] || { echo "[ERR] ${ENV_FILE} missing — homepage/.env must exist (OIDC keys)"; exit 1; }

# bw 2026.10.1: `--quiet` prints NOTHING (broken) — use the repo's plain
# `bw get username/password <item>` convention (provision-nas-credentials.sh).
grep -q '"unlocked"' < <(bw status) || { echo "[ERR] Bitwarden session not unlocked — export BW_SESSION=\"\$(bw unlock --raw)\""; exit 1; }
TOK_ID="$(bw get username homepage-pve-token 2>/dev/null || true)"
TOK_SECRET="$(bw get password homepage-pve-token 2>/dev/null || true)"
[ -n "${TOK_ID}" ] && [ -n "${TOK_SECRET}" ] || {
  echo "[ERR] Bitwarden item homepage-pve-token needs username (token ID) + password (secret) fields" >&2
  exit 1
}

sed -i "/^HOMEPAGE_VAR_PVE_TOKEN_ID=/d;/^HOMEPAGE_VAR_PVE_TOKEN_SECRET=/d" "${ENV_FILE}"
printf 'HOMEPAGE_VAR_PVE_TOKEN_ID=%s\n' "${TOK_ID}" >> "${ENV_FILE}"
printf 'HOMEPAGE_VAR_PVE_TOKEN_SECRET=%s\n' "${TOK_SECRET}" >> "${ENV_FILE}"
chmod 0600 "${ENV_FILE}"
echo "[+] Wrote HOMEPAGE_VAR_PVE_TOKEN_ID + HOMEPAGE_VAR_PVE_TOKEN_SECRET to ${ENV_FILE}"

# Probe: the token must be accepted by the PVE API (401 = perms missing).
# The secret flows stdin -> container -> curl argv only; never stdout.
CODE="$(printf 'PVEAPIToken=%s=%s' "${TOK_ID}" "${TOK_SECRET}" |
  podman exec -i caddy sh -c 'curl -sk -o /dev/null -w "%{http_code}" -H "Authorization: $(cat)" https://192.168.178.200:8006/api2/json/version')"
[ "${CODE}" = "200" ] || {
  echo "[ERR] PVE API probe: HTTP ${CODE} (expected 200) — check PVEAuditor on / + API-token permission + Privilege Separation" >&2
  exit 1
}
echo "[+] PVE API probe: HTTP 200 (token accepted)"
echo "    next: podman-compose up -d --force-recreate (env is baked at container creation)"
