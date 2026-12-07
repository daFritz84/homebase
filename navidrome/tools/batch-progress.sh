#!/usr/bin/env bash
# Show fix-all-split.sh batch progress: probe one file per folder ON THE SHARE
# (rclone cat + ffprobe) and count folders whose album_artist tag is set.
# mtime checks are useless: Nextcloud keeps original file mtimes on versioned
# uploads, so a fixed file never looks "fresh" (2026-12-07). One download
# (~5 MB) per folder — run occasionally, not in a tight watch.
# Usage: ./batch-progress.sh [tsv]
SERVER="${SERVER:-chef@192.168.178.249}"
TSV="${1:-/tmp/kilo/split-compilations.tsv}"
total=$(wc -l < "$TSV")
n=0
while IFS=$'\t' read -r kind share rest; do
  ssh "$SERVER" 'read -r SHARE; cd ~/src/homebase/backup && set -a && . ./.env.secret && set +a && f=$(~/.local/bin/rclone lsf homebase:"$SHARE" --files-only 2>/dev/null | head -1) && ~/.local/bin/rclone cat "homebase:$SHARE/$f" 2>/dev/null' <<< "$share" > /tmp/kilo/progress-probe.bin
  aa=$(ffprobe -hide_banner -loglevel error -show_entries format_tags=album_artist -of csv=p=0 /tmp/kilo/progress-probe.bin 2>/dev/null || true)
  [ -n "$aa" ] && n=$((n + 1))
done < "$TSV"
echo "$n/$total folders with ALBUMARTIST set on the share"
