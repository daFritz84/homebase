#!/usr/bin/env bash
# Show fix-all-split.sh batch progress without touching the share: the driver
# removes each folder's /tmp/kilo/tagfix/<name> dir after a successful fix, so
# remaining dirs = not-yet-done (the newest one is the folder in flight).
# Usage: watch -n 30 ./navidrome/tools/batch-progress.sh [tsv]
TSV="${1:-/tmp/kilo/split-compilations.tsv}"
total=$(wc -l < "$TSV")
cur=$(ls /tmp/kilo/tagfix 2>/dev/null | wc -l)
echo "$((total - cur))/$total folders done"
[ "$cur" -gt 0 ] && echo "in flight: $(ls -t /tmp/kilo/tagfix | head -1)"
