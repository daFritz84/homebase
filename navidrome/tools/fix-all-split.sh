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
min_mtime="$(date -d '1 day ago' +%Y-%m-%dT%H:%M:%S)"
ok=0; fail=0; rollback=0

while IFS=$'\t' read -r kind share album na miss aa; do
  echo "=== $kind $share -> \"$aa\""
  if "$here/fix-album-artist.sh" "$share" "$aa"; then
    fresh=$(ssh -n "$SERVER" "cd ~/src/homebase/backup && set -a && . ./.env.secret && set +a && ~/.local/bin/rclone lsf homebase:'${share}' --files-only --min-mtime '${min_mtime}' 2>/dev/null | wc -l")
    total=$(ssh -n "$SERVER" "cd ~/src/homebase/backup && set -a && . ./.env.secret && set +a && ~/.local/bin/rclone lsf homebase:'${share}' --files-only 2>/dev/null | wc -l")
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
done < "$TSV"

echo "[*] done: ${ok} folders ok, ${fail} failed, ${rollback} rollback-risk"
