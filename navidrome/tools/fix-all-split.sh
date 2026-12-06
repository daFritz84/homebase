#!/usr/bin/env bash
set -uo pipefail

## Batch driver: feed find-split-compilations.sh output to fix-album-artist.sh.
## After each folder, verifies the share side: fixed files must carry a fresh
## mtime (the PC Nextcloud client rolled 3/16 Death Proof files back to their
## 2020 versions once). Folders whose share files show no fresh mtime are
## reported as ROLLBACK-RISK.
##
## Usage: ./fix-all-split.sh <tsv from find-split-compilations.sh>

SERVER="${SERVER:-chef@192.168.178.249}"
TSV="${1:?usage: fix-all-split.sh <tsv from find-split-compilations.sh>}"
here="$(cd "$(dirname "$0")" && pwd)"
ok=0; fail=0; rollback=0

while IFS=$'\t' read -r -u 3 kind share album na miss aa; do
  echo "=== $kind $share -> \"$aa\""
  if "$here/fix-album-artist.sh" "$share" "$aa"; then
    fresh=$(ssh "$SERVER" 'read -r SHARE; cd ~/src/homebase/backup && set -a && . ./.env.secret && set +a && ~/.local/bin/rclone lsf homebase:"$SHARE" --files-only --max-age 24h 2>/dev/null | wc -l' <<< "$share")
    total=$(ssh "$SERVER" 'read -r SHARE; cd ~/src/homebase/backup && set -a && . ./.env.secret && set +a && ~/.local/bin/rclone lsf homebase:"$SHARE" --files-only 2>/dev/null | wc -l' <<< "$share")
    echo "[*] share: ${fresh}/${total} files with mtime in last 24h"
    # Stale VFS cache entries of changed files cause rclone Content-Range
    # IO errors (size mismatch) -> drop the folder's cache subtree.
    rel="${share#Music/}"
    rel_q=$(printf "%s" "$rel" | sed "s/'/'\\\\''/g")
    ssh "$SERVER" "podman exec navidrome_navidrome_1 sh -c 'rm -rf /cache/vfs/music*/${rel_q}'" 2>/dev/null || true
    if [ "${fresh}" -eq 0 ]; then
      echo "[WARN] ROLLBACK-RISK: no fresh files on share for ${share}"
      rollback=$((rollback + 1))
    fi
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
