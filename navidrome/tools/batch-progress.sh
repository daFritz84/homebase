#!/usr/bin/env bash
# Show fix-all-split.sh batch progress: counts folders whose files carry a
# fresh mtime on the share (fixed in the last 24h). One rclone listing per
# folder (~76 calls, a few minutes) — run occasionally, not in a tight watch.
# Usage: ./navidrome/tools/batch-progress.sh [tsv]
SERVER="${SERVER:-chef@192.168.178.249}"
TSV="${1:-/tmp/kilo/split-compilations.tsv}"
total=$(wc -l < "$TSV")
n=0
while IFS=$'\t' read -r kind share rest; do
  c=$(ssh "$SERVER" 'read -r SHARE; cd ~/src/homebase/backup && set -a && . ./.env.secret && set +a && ~/.local/bin/rclone lsf homebase:"$SHARE" --files-only --max-age 24h 2>/dev/null | wc -l' <<< "$share")
  [ "$c" -gt 0 ] && n=$((n + 1))
done < "$TSV"
echo "$n/$total folders fixed on share (last 24h)"
