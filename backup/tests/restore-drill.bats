#!/usr/bin/env bats

## The restore drill is exercised entirely against fixture archives and a
## restic stub. It never opens the live repository or invokes Podman.

setup() {
  SANDBOX="$(mktemp -d)"
  export HOME="${SANDBOX}/home"
  export RESTIC_FIXTURE="${SANDBOX}/fixture"
  export RESTORE_TARGET_LOG="${SANDBOX}/restore-target"
  export RESTORE_TARGET_MODE_LOG="${SANDBOX}/restore-target-mode"
  export RESTIC_CALL_LOG="${SANDBOX}/restic-calls"
  export REAL_TAR="$(command -v tar)"
  SCRIPT="${SANDBOX}/repo/backup/restore-drill.sh"

  mkdir -p "${HOME}" "${SANDBOX}/bin" "${SANDBOX}/repo/backup" \
    "${RESTIC_FIXTURE}/.local/share/authelia/backups" \
    "${RESTIC_FIXTURE}/.local/share/jellyfin/backups" \
    "${SANDBOX}/authelia/db" "${SANDBOX}/authelia/keys" \
    "${SANDBOX}/jellyfin/data/data"
  cp "${BATS_TEST_DIRNAME}/../restore-drill.sh" "${SCRIPT}"
  : > "${SANDBOX}/repo/backup/.env.secret"

  printf 'dn: dc=example,dc=test\nobjectClass: top\n\n' > "${SANDBOX}/authelia/ldap.ldif"
  printf 'fixture-only-signing-key\n' > "${SANDBOX}/authelia/keys/oidc.key"
  python3 - "${SANDBOX}/authelia/db/authelia.db" \
    "${SANDBOX}/jellyfin/data/data/jellyfin.db" <<'PY'
import sqlite3
import sys

for path in sys.argv[1:]:
    with sqlite3.connect(path) as db:
        db.execute("CREATE TABLE fixture (value TEXT)")
        db.execute("INSERT INTO fixture VALUES ('ok')")
PY

  make_archives

  cat > "${SANDBOX}/bin/restic" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "${RESTIC_CALL_LOG}"
[[ "${1:-}" == restore ]] || exit 90
target=""
while (($#)); do
  if [[ "$1" == --target ]]; then
    shift
    target="$1"
    break
  fi
  shift
done
[[ -n "${target}" ]]
printf '%s\n' "${target}" > "${RESTORE_TARGET_LOG}"
stat -c '%a' "${target}" > "${RESTORE_TARGET_MODE_LOG}"
[[ "${RESTIC_FAIL_RESTORE:-0}" == 0 ]] || exit 1
cp -a "${RESTIC_FIXTURE}/." "${target}/"
STUB

  cat > "${SANDBOX}/bin/tar" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == -xf && "${TAR_FAIL_EXTRACT:-0}" == 1 ]]; then
  exit 2
fi
exec "${REAL_TAR}" "$@"
STUB
  chmod +x "${SANDBOX}/bin/restic" "${SANDBOX}/bin/tar"
  export PATH="${SANDBOX}/bin:${PATH}"
}

teardown() {
  rm -rf -- "${SANDBOX}"
}

make_archives() {
  local authelia_dir jellyfin_dir
  authelia_dir="${SANDBOX}/authelia"
  jellyfin_dir="${SANDBOX}/jellyfin"
  rm -f "${RESTIC_FIXTURE}/.local/share/authelia/backups/"* \
    "${RESTIC_FIXTURE}/.local/share/jellyfin/backups/"*
  "${REAL_TAR}" -czf \
    "${RESTIC_FIXTURE}/.local/share/authelia/backups/authelia-2026-12-30-0315.tar.gz" \
    -C "${authelia_dir}" .
  "${REAL_TAR}" -cf \
    "${RESTIC_FIXTURE}/.local/share/jellyfin/backups/jellyfin-data-2026-12-30-0315.tar" \
    -C "${jellyfin_dir}" .
}

assert_restore_target_cleaned() {
  local target
  [ -s "${RESTORE_TARGET_LOG}" ]
  IFS= read -r target < "${RESTORE_TARGET_LOG}"
  [ -n "${target}" ]
  [ ! -e "${target}" ]
}

@test "restores current and legacy archives and validates required state" {
  run "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"Authelia SQLite integrity"* ]]
  [[ "${output}" == *"Authelia OIDC signing key present"* ]]
  [[ "${output}" == *"Jellyfin SQLite integrity"* ]]
  [[ "${output}" == *"Restore drill PASS"* ]]
  [ "$(wc -l < "${RESTIC_CALL_LOG}")" -eq 1 ]
  local restic_call target_mode
  IFS= read -r restic_call < "${RESTIC_CALL_LOG}"
  [[ "${restic_call}" == "restore latest --target "* ]]
  IFS= read -r target_mode < "${RESTORE_TARGET_MODE_LOG}"
  [ "${target_mode}" = 700 ]
  assert_restore_target_cleaned
}

@test "missing required database fails and cleans restored secrets" {
  rm -f "${SANDBOX}/jellyfin/data/data/jellyfin.db"
  make_archives

  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Jellyfin database missing or empty"* ]]
  [[ "${output}" == *"Restore drill FAIL"* ]]
  assert_restore_target_cleaned
}

@test "corrupt SQLite database fails without exposing its contents" {
  printf 'not a sqlite database\n' > "${SANDBOX}/jellyfin/data/data/jellyfin.db"
  make_archives

  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Jellyfin SQLite integrity check failed"* ]]
  [[ "${output}" != *"not a sqlite database"* ]]
  assert_restore_target_cleaned
}

@test "unreadable archive fails the drill" {
  printf 'not a tar archive\n' > \
    "${RESTIC_FIXTURE}/.local/share/jellyfin/backups/jellyfin-data-2026-12-31-0315.tar"

  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"is not a readable tar archive"* ]]
  assert_restore_target_cleaned
}

@test "archive extraction failure fails and cleans temporary data" {
  export TAR_FAIL_EXTRACT=1

  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"Authelia archive did not extract"* ]]
  [[ "${output}" == *"Jellyfin archive did not extract"* ]]
  assert_restore_target_cleaned
}

@test "restic restore failure cleans its private target" {
  export RESTIC_FAIL_RESTORE=1

  run "${SCRIPT}"
  [ "${status}" -eq 1 ]
  assert_restore_target_cleaned
}
