#!/usr/bin/env bash
set -euo pipefail

## One-way mirror of the BookOrbit library master (/srv/books) to the Storage
## Share (Nextcloud) — the offsite replica behind bookorbit-books-sync.timer
## (docs/services.md "Books volume", runbook in docs/operations.md).
##
##   ./sync-books-to-share.sh [--dry-run]
##
## rclone sync is a MIRROR: files deleted on the server are deleted on the
## Share (Nextcloud trashbin/versions are the recovery net — retention probed
## and recorded in docs/operations.md). The Share copy is SERVER-OWNED: the
## PC's Nextcloud client must selective-sync-exclude Sync/Books (and
## Sync/Calibre) — PC edits would be clobbered by the next push.
##
## Env: sources .env.secret in-script (the backup/run-weekly-backups.sh
## pattern — the systemd unit has NO EnvironmentFile=). The books: remote
## comes from RCLONE_CONFIG_BOOKS_* (provision-bookorbit-secrets.sh).
##
## Stats: writes books_sync.prom to the node_exporter textfile dir on BOTH
## paths (the run-weekly-backups.sh trap pattern) — alerts
## monitoring/vmalert/rules/books.yml (BooksSyncStale/Critical, BooksSyncFailed).
## files/bytes are best-effort parses of the rclone summary (0 when
## unparseable); the timestamp + ok flag are the alerting signals.

cd "$(dirname "$(readlink -f "$0")")"

# rclone lives in ~/.local/bin (backup/install-rclone.sh); systemd user units
# have that PATH, a bare `ssh host 'cmd'` shell does not — add it.
PATH="${HOME}/.local/bin:${PATH}"

[ -f .env.secret ] || { echo "[ERR] .env.secret missing — run ./provision-bookorbit-secrets.sh"; exit 1; }
set -a
# shellcheck disable=SC1091
. ./.env.secret
set +a

SRC="${BOOKS_HOST_DIR:-/srv/books}"
DST="books:Sync/Books"
TEXTFILE_DIR="${TEXTFILE_DIR:-${HOME}/.local/share/node-exporter/textfile}"
STATE_DIR="${HOME}/.local/share/bookorbit"
mkdir -p "${TEXTFILE_DIR}" "${STATE_DIR}"

DRY_RUN=0
[ "${1:-}" = "--dry-run" ] && DRY_RUN=1

# Invoked via the EXIT trap below (shellcheck SC2329 "never invoked" is a
# false positive — the disable must sit at the DEFINITION, where the report
# lands, not at the trap line).
# shellcheck disable=SC2329
write_prom() {
  local ts files bytes out
  ts="$(cat "${STATE_DIR}/books-sync-last-success" 2>/dev/null || echo 0)"
  files="$(cat "${STATE_DIR}/books-sync-last-files" 2>/dev/null || echo 0)"
  bytes="$(cat "${STATE_DIR}/books-sync-last-bytes" 2>/dev/null || echo 0)"
  out="$(mktemp)"
  {
    printf 'books_sync_last_success_timestamp_seconds %s\n' "${ts}"
    printf 'books_sync_ok %s\n' "${RUN_OK}"
    printf 'books_sync_files_transferred_total %s\n' "${files}"
    printf 'books_sync_bytes_total %s\n' "${bytes}"
  } > "${out}"
  # Atomic replace (node_exporter reads the dir on each scrape).
  mv -f "${out}" "${TEXTFILE_DIR}/books_sync.prom"
}
RUN_OK=0
# Dry runs must not pollute the alerting metrics.
if [ "${DRY_RUN}" = 0 ]; then
  trap write_prom EXIT
fi

# Book-format filter: the library IS book formats. Sync/Books on the Share
# may hold extra files (video courses, magazine jpg covers, docx) — rclone
# filter rules apply to DELETIONS too, so excluded files are invisible to
# the mirror: they are never transferred AND never deleted from the Share.
# `zip` joined the list (2026-12-11 restructure): code/tool supplements are
# co-located in the book dirs on the server, so they are mirrored too —
# Share-side zips the server lacks are DELETED by the mirror (intended
# dedup; Nextcloud trashbin is the net). Video-course zips live in
# Sync/Courses (outside this tree) and are unaffected.
BOOK_INCLUDE='**.{epub,pdf,mobi,azw3,azw,fb2,kepub,cbz,cbr,djvu,zip}'
# DRY_RUN=0 is a NON-EMPTY string: ${DRY_RUN:+...} would expand on real runs
# too — build the rclone args as an array, gated on the numeric flag.
rclone_args=(sync "${SRC}" "${DST}" --transfers 4 --checkers 8
             --ignore-case --include "${BOOK_INCLUDE}"
             --stats-one-line --stats 100000h -P)
[ "${DRY_RUN}" = 1 ] && rclone_args+=(--dry-run)
dry_suffix=""
[ "${DRY_RUN}" = 1 ] && dry_suffix=" (dry-run)"
echo "[*] books sync ${SRC} -> ${DST} $(date -Is)${dry_suffix}"
stats="$(mktemp)"
if rclone "${rclone_args[@]}" 2>&1 | tee "${stats}"; then
  RUN_OK=1
  if [ "${DRY_RUN}" = 0 ]; then
    printf '%s\n' "$(date +%s)" > "${STATE_DIR}/books-sync-last-success"
    parsed="$(python3 -c '
import re, sys
units = {"B": 1, "KiB": 1024, "MiB": 1024**2, "GiB": 1024**3, "TiB": 1024**4}
txt = open(sys.argv[1]).read()
m = re.search(r"Transferred:\s+([\d.]+)\s+(\w+)\s*/", txt)
b = int(float(m.group(1)) * units.get(m.group(2), 1)) if m else 0
m = re.search(r"Transferred:\s+(\d+)\s*/\s*(\d+)", txt)
f = int(m.group(2)) if m else 0
print(f, b)
' "${stats}" 2>/dev/null || echo "0 0")"
    files="${parsed%% *}"
    bytes="${parsed##* }"
    printf '%s\n' "${files}" > "${STATE_DIR}/books-sync-last-files"
    printf '%s\n' "${bytes}" > "${STATE_DIR}/books-sync-last-bytes"
  fi
  echo "[✓] books sync complete $(date -Is)"
else
  echo "[ERR] rclone sync FAILED (token expired? WAN down? quota full? see journalctl --user -u bookorbit-books-sync.service)" >&2
fi
rm -f "${stats}"
# RUN_OK=1 (success) -> exit 0; RUN_OK=0 (failure) -> exit 1.
exit $((1 - RUN_OK))
