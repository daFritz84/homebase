#!/usr/bin/env bats

## Functional tests for backup/run-weekly-backups.sh — the orchestrator for
## the irreplaceable-data pipeline (docs/operations.md "Backups").
##
## Isolation rules honored here (see .kilo plans review):
##   - run-weekly-backups.sh cd's to its own dir and sources ./backup.conf +
##     ./.env.secret from there, and REPO_ROOT is its PARENT dir — so the test
##     runs against a sandboxed repo copy: <sandbox>/repo/backup/ (scripts +
##     fake env) and <sandbox>/repo/<svc>/ (stub backup scripts), never the
##     real tree.
##   - STATE_DIR is hardcoded to ${HOME}/.local/share/backup — HOME is
##     overridden per test.
##   - export-backup-stats.sh honors TEXTFILE_DIR — overridden per test.
##   - restic is invoked by bare name — a PATH stub records argv and controls
##     exit codes (RESTIC_BACKUP_EXIT).

setup() {
  SANDBOX="$(mktemp -d)"
  export HOME="${SANDBOX}/home"
  mkdir -p "${HOME}" "${SANDBOX}/bin" "${SANDBOX}/textfile" "${SANDBOX}/repo/backup"

  export TEXTFILE_DIR="${SANDBOX}/textfile"
  export RESTIC_LOG="${SANDBOX}/restic.log"
  : > "${RESTIC_LOG}"

  local src="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  cp "${src}/run-weekly-backups.sh" "${src}/export-backup-stats.sh" \
     "${src}/refresh-repo-size.sh" "${src}/backup.conf" "${SANDBOX}/repo/backup/"
  : > "${SANDBOX}/repo/backup/.env.secret"

  cat > "${SANDBOX}/bin/restic" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "${RESTIC_LOG}"
case "${1:-}" in
  backup) exit "${RESTIC_BACKUP_EXIT:-0}" ;;
  stats) echo '{"total_size": 1234}' ;;
  *) exit 0 ;;
esac
STUB
  chmod +x "${SANDBOX}/bin/restic"
  export PATH="${SANDBOX}/bin:${PATH}"

  # One stub backup script per SERVICES entry (the orchestrator discovers
  # <repo>/<svc>/backup-*.sh and each stub drops one archive where the real
  # scripts would).
  # global (not local) so tests can iterate the same list
  mapfile -t entries < <(sed -nE 's/^[[:space:]]+"([^"]+):([^"]+)".*/\1 \2/p' \
    "${SANDBOX}/repo/backup/backup.conf")
  [ "${#entries[@]}" -gt 0 ]
  local entry svc prefix
  for entry in "${entries[@]}"; do
    svc="${entry%% *}"
    prefix="${entry##* }"
    mkdir -p "${SANDBOX}/repo/${svc}"
    cat > "${SANDBOX}/repo/${svc}/backup-stub.sh" <<STUB
#!/usr/bin/env bash
set -euo pipefail
d="\${HOME}/.local/share/${svc}/backups"
mkdir -p "\${d}"
touch "\${d}/${prefix}-\$(date +%s%N).tar"
STUB
    chmod +x "${SANDBOX}/repo/${svc}/backup-stub.sh"
  done
}

teardown() {
  rm -rf -- "${SANDBOX}"
}

@test "happy path: run succeeds, prom + repo-size written, retention flags passed through" {
  run "${SANDBOX}/repo/backup/run-weekly-backups.sh"
  [ "$status" -eq 0 ]

  [ -f "${TEXTFILE_DIR}/backup.prom" ]
  grep -q '^backup_last_run_success 1$' "${TEXTFILE_DIR}/backup.prom"
  grep -q '^restic_repo_size_bytes 1234$' "${TEXTFILE_DIR}/backup.prom"

  # every SERVICES entry produced an archive + ran its backup script
  local entry svc prefix
  for entry in "${entries[@]}"; do
    svc="${entry%% *}"
    prefix="${entry##* }"
    [ -n "$(find "${HOME}/.local/share/${svc}/backups" -maxdepth 1 \
      -name "${prefix}-*.tar" -print -quit)" ]
  done

  # restic was called: backup, check, and forget with the backup.conf flags
  grep -q '^backup ' "${RESTIC_LOG}"
  grep -q '^check' "${RESTIC_LOG}"
  grep -q "^forget --keep-weekly 5 --keep-monthly 6 --keep-last 2$" "${RESTIC_LOG}"
}

@test "upload failure: run exits 1, forget never runs, local archives survive (prune skipped)" {
  export RESTIC_BACKUP_EXIT=1
  run "${SANDBOX}/repo/backup/run-weekly-backups.sh"
  [ "$status" -eq 1 ]

  grep -q '^backup_last_run_success 0$' "${TEXTFILE_DIR}/backup.prom"
  ! grep -q '^forget' "${RESTIC_LOG}"
  # prune-after-verify guard: the archives the stubs created are all still there
  local n
  n="$(find "${HOME}/.local/share" -maxdepth 3 -name '*-*.tar' | wc -l)"
  [ "${n}" -gt 0 ]
}

@test "prune-after-verify: only the newest LOCAL_KEEP archives per service survive" {
  # shrink retention so the single stub archive is not enough to mask pruning
  sed -i 's/^LOCAL_KEEP=.*/LOCAL_KEEP=2/' "${SANDBOX}/repo/backup/backup.conf"

  local svc="wanderer" prefix="wanderer-data" d
  d="${HOME}/.local/share/${svc}/backups"
  mkdir -p "${d}"
  # three stale archives older than anything the stub run will create
  touch -d "3 days ago" "${d}/${prefix}-old3.tar"
  touch -d "2 days ago" "${d}/${prefix}-old2.tar"
  touch -d "1 day ago" "${d}/${prefix}-old1.tar"

  run "${SANDBOX}/repo/backup/run-weekly-backups.sh"
  [ "$status" -eq 0 ]

  local kept
  kept="$(find "${d}" -maxdepth 1 -name "${prefix}-*.tar" -printf '%f\n' | sort)"
  [ "$(printf '%s\n' "${kept}" | wc -l)" -eq 2 ]
  # the two oldest are gone; a fresh + one older archive remain
  [[ "${kept}" != *old3* ]]
  [[ "${kept}" != *old2* ]]
}