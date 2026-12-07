#!/usr/bin/env bash
set -uo pipefail

## Batch driver: feed find-split-compilations.sh output to fix-album-artist.sh.
## After each folder, verifies the share side by TAG (rclone cat one file,
## ffprobe album_artist): the PC Nextcloud client rolled fixed files back to
## their old versions twice (Death Proof 3/16, Trance Voices Vol. 8 35/35),
## and mtime checks are useless (Nextcloud keeps original mtimes on versioned
## uploads). Mismatches are reported as ROLLBACK-RISK.
## PAUSE the PC's Nextcloud sync client before running — it rolls back.
##
## Usage: ./fix-all-split.sh <tsv from find-split-compilations.sh>

SERVER="${SERVER:-chef@192.168.178.249}"
TSV="${1:?usage: fix-all-split.sh <tsv from find-split-compilations.sh>}"
here="$(cd "$(dirname "$0")" && pwd)"
ok=0; fail=0; rollback=0

while IFS=$'\t' read -r -u 3 _ share _ _ _ aa; do
  echo "=== $kind $share -> \"$aa\""
  if "$here/fix-album-artist.sh" "$share" "$aa"; then
    # Verify on the share by TAG, not mtime: Nextcloud keeps the original
    # file mtime on versioned uploads, so freshness checks never see the
    # fix (2026-12-07). Probe one file per folder via rclone cat.
    ssh "$SERVER" 'read -r SHARE; cd ~/src/homebase/backup && set -a && . ./.env.secret && set +a && f=$(~/.local/bin/rclone lsf homebase:"$SHARE" --files-only 2>/dev/null | head -1) && ~/.local/bin/rclone cat "homebase:$SHARE/$f" 2>/dev/null' <<< "$share" > /tmp/kilo/probe-share.bin
    share_aa=$(ffprobe -hide_banner -loglevel error -show_entries format_tags=album_artist -of csv=p=0 /tmp/kilo/probe-share.bin 2>/dev/null || true)
    echo "[*] share tag check: album_artist='${share_aa}' (want '${aa}')"
    [ "${share_aa}" = "${aa}" ] || echo "[WARN] share tag mismatch for ${share} — PC client rollback?"
    # Stale VFS cache entries of changed files cause rclone Content-Range
    # IO errors (size mismatch) -> drop the folder's cache subtree. The glob
    # must stay OUTSIDE the quotes (a fully-quoted path never expands) and
    # the path must be quoted (folder names contain spaces). Dropping the
    # on-disk cache is NOT enough: the mount keeps inodes in RAM, so a
    # rescan of changed files needs `systemctl --user restart
    # podman-compose@navidrome` to reset the mount (2026-12-07).
    rel="${share#Music/}"
    rel_q=$(printf "%s" "$rel" | sed "s/'/'\\\\''/g")
    # shellcheck disable=SC2029  # ${rel_q} expands client-side, by design
    ssh "$SERVER" "podman exec navidrome_navidrome_1 sh -c \"rm -rf /cache/vfs/music*/'${rel_q}'\"" 2>/dev/null || true
    [ "${share_aa}" = "${aa}" ] || rollback=$((rollback + 1))
    ok=$((ok + 1))
  else
    echo "[ERR] fix failed for ${share}"
    fail=$((fail + 1))
  fi
  rm -rf "/tmp/kilo/tagfix/$(basename "${share}" | tr ' /' '--')"
# fd 3: the fix tool's ssh/scp must NOT inherit the TSV as stdin (they ate it
# and the loop skipped 75/76 folders on the first run, 2026-12-06)
done 3< "$TSV"

echo "[*] done: ${ok} folders ok, ${fail} failed, ${rollback} rollback-risk"
