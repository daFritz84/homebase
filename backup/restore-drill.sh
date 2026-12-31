#!/usr/bin/env bash
set -euo pipefail
umask 077

## Quarterly restore drill — "a backup you never restored is a hope, not a
## plan" (docs/operations.md, "Backups"). Manual by design: the drill needs
## judgement (which service, how deep), so it is NOT on a timer.
##
## What it proves, end to end, against the LIVE offsite repo:
##   1. the app token + repo key decrypt the repo (restic restore latest);
##   2. every current or legacy archive is a readable tar;
##   3. Authelia's LDIF, SQLite DB, and OIDC key restore;
##   4. Jellyfin's SQLite DB restores and passes integrity_check.
##
## Read-only against the repo; extracted secrets stay in a mode-700 temp dir
## under /tmp and are removed on exit. No services are started or stopped.
## Run from the backup directory on the server:
##   ./restore-drill.sh

cd "$(dirname "$(readlink -f "$0")")"

# restic lives in ~/.local/bin (install-restic.sh); systemd user units have
# that PATH, a bare `ssh host 'cmd'` shell does not — add it.
PATH="${HOME}/.local/bin:${PATH}"

[ -f .env.secret ] || { echo "[ERR] .env.secret missing — run ./provision-backup-secrets.sh"; exit 1; }
set -a
# shellcheck disable=SC1091
. ./.env.secret
set +a

command -v restic >/dev/null || { echo "[ERR] restic not found — run ./install-restic.sh"; exit 1; }
command -v python3 >/dev/null || { echo "[ERR] python3 not found"; exit 1; }

target="$(mktemp -d /tmp/restic-drill.XXXXXX)"
trap 'rm -rf "${target}"' EXIT

echo "[*] Restoring latest snapshot into a private temporary directory"
restic restore latest --target "${target}"

fails=0
fail() {
  echo "    [FAIL] $1" >&2
  fails=$((fails + 1))
}

latest_archive() {
  local prefix="$1"
  local -a candidates=()
  mapfile -d '' -t candidates < <(
    find "${target}" -type f \( -name "${prefix}-*.tar" -o -name "${prefix}-*.tar.gz" \) -print0 | sort -z
  )
  if [ "${#candidates[@]}" -gt 0 ]; then
    printf '%s' "${candidates[${#candidates[@]}-1]}"
  fi
}

extract_archive() {
  local archive="$1" destination="$2" name="$3"
  mkdir -p "${destination}"
  if tar -xf "${archive}" -C "${destination}" --no-same-owner --no-same-permissions 2>/dev/null; then
    echo "    [ok] ${name} extracted"
    return 0
  fi
  fail "${name} archive did not extract"
  return 1
}

check_sqlite() {
  local name="$1" database="$2"
  if [ ! -s "${database}" ]; then
    fail "${name} database missing or empty"
    return
  fi
  if python3 - "${database}" <<'PY'
import pathlib
import sqlite3
import sys

uri = pathlib.Path(sys.argv[1]).resolve().as_uri() + "?mode=ro&immutable=1"
try:
    with sqlite3.connect(uri, uri=True) as db:
        if db.execute("PRAGMA integrity_check").fetchall() != [("ok",)]:
            raise sqlite3.DatabaseError("integrity check failed")
except sqlite3.Error:
    sys.exit(1)
PY
  then
    echo "    [ok] ${name} SQLite integrity"
  else
    fail "${name} SQLite integrity check failed"
  fi
}

echo "[*] tar integrity of every archive in the snapshot"
mapfile -d '' -t archives < <(
  find "${target}" -type f \( -name '*.tar' -o -name '*.tar.gz' \) -print0 | sort -z
)
if [ "${#archives[@]}" -eq 0 ]; then
  fail "no tar archives found in the restored snapshot"
fi
for archive in "${archives[@]}"; do
  if tar -tf "${archive}" >/dev/null 2>&1; then
    echo "    [ok] $(basename "${archive}")"
  else
    fail "$(basename "${archive}") is not a readable tar archive"
  fi
done

echo "[*] Authelia restore checks"
authelia_archive="$(latest_archive authelia)"
if [ -n "${authelia_archive}" ]; then
  authelia_stage="${target}/.drill/authelia"
  if extract_archive "${authelia_archive}" "${authelia_stage}" Authelia; then
    ldif="$(find "${authelia_stage}" -type f -name ldap.ldif -print -quit)"
    if [ -n "${ldif}" ] && [ -s "${ldif}" ]; then
      dn_count="$(grep -c '^dn: ' "${ldif}" || true)"
      if [ "${dn_count}" -gt 0 ]; then
        echo "    [ok] Authelia LDIF contains ${dn_count} entries"
      else
        fail "Authelia LDIF has no dn entries"
      fi
    else
      fail "Authelia LDIF missing or empty"
    fi

    authelia_db="$(find "${authelia_stage}" -type f -path '*/db/authelia.db' -print -quit)"
    check_sqlite Authelia "${authelia_db}"

    if [ -s "${authelia_stage}/keys/oidc.key" ]; then
      echo "    [ok] Authelia OIDC signing key present"
    else
      fail "Authelia OIDC signing key missing or empty"
    fi
  fi
else
  fail "no Authelia archive in the snapshot"
fi

echo "[*] Jellyfin restore checks"
jellyfin_archive="$(latest_archive jellyfin-data)"
if [ -n "${jellyfin_archive}" ]; then
  jellyfin_stage="${target}/.drill/jellyfin"
  if extract_archive "${jellyfin_archive}" "${jellyfin_stage}" Jellyfin; then
    jellyfin_db="${jellyfin_stage}/data/data/jellyfin.db"
    check_sqlite Jellyfin "${jellyfin_db}"
  fi
else
  fail "no Jellyfin archive in the snapshot"
fi

echo
if [ "${fails}" = 0 ]; then
  echo "[✓] Restore drill PASS $(date -Is)"
else
  echo "[ERR] Restore drill FAIL: ${fails} check(s) failed" >&2
  exit 1
fi
