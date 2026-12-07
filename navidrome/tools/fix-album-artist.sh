#!/usr/bin/env bash
set -euo pipefail

## Fix multi-artist compilation grouping in Navidrome: albums where every
## track has a different ARTIST and NO ALBUMARTIST (TPE2) split into one
## album per track (Navidrome groups by ALBUM + ALBUMARTIST, falling back to
## the track artist). This tool writes ALBUMARTIST into every audio file of
## one share folder that lacks it — losslessly (ffmpeg -c copy, no re-encode,
## embedded cover art and all other tags preserved).
##
## The library lives on the Storage Share and Navidrome's mount is read-only
## by design, so the fix touches the files on the share: the folder is
## downloaded via the server's rclone (the backup-pipeline remote), fixed
## locally with ffmpeg, uploaded back (rclone copy — never deletes), and the
## daily Navidrome scan (04:00) re-imports the changed files.
##
## The share is the primary copy; the PC holds a Nextcloud-sync-client
## replica, so the changed files propagate to the PC automatically.
##
## Run from the workstation (needs ffmpeg + ffprobe + ssh key to the server).
## Usage:
##   ./fix-album-artist.sh "Music/Death Proof OST" ["Various Artists"]

SERVER="${SERVER:-chef@192.168.178.249}"
# shellcheck disable=SC2016  # $HOME expands in the REMOTE shell (ssh string)
RCLONE='$HOME/.local/bin/rclone'
SHARE="${1:?usage: fix-album-artist.sh \"<share folder, e.g. Music/Death Proof OST>\" [albumartist]}"
ALBUMARTIST="${2:-Various Artists}"

name="$(basename "$SHARE" | tr ' /' '--')"
tmp_local="/tmp/kilo/tagfix/${name}"
tmp_server="/tmp/tagfix-${name}"
# Folder names contain apostrophes/spaces: pass the share path to the remote
# via stdin (read -r SHARE) — ssh joins args and the remote re-parses, so
# any local escaping (incl. printf %q) breaks; stdin is quoting-proof.

command -v ffmpeg >/dev/null || { echo "[ERR] ffmpeg not found"; exit 1; }
command -v ffprobe >/dev/null || { echo "[ERR] ffprobe not found"; exit 1; }

echo "[*] Downloading share:'${SHARE}' via ${SERVER}"
ssh "$SERVER" 'read -r SHARE; mkdir -p "'"$tmp_server"'" && cd ~/src/homebase/backup && set -a && . ./.env.secret && set +a && '"$RCLONE"' copy homebase:"$SHARE" "'"$tmp_server"'"/' <<< "$SHARE"
rm -rf "${tmp_local}"
mkdir -p "${tmp_local}"
scp -r "${SERVER}:${tmp_server}/." "${tmp_local}/"

fixed=0
skipped=0
while IFS= read -r -d '' f; do
  case "${f##*.}" in
    mp3|MP3|flac|FLAC|m4a|M4A|ogg|OGG) ;;
    *) continue ;;
  esac
  if [ "${FORCE:-0}" != "1" ]; then
    existing=$(ffprobe -hide_banner -loglevel error -show_entries format_tags=album_artist -of csv=p=0 "$f" 2>/dev/null || true)
    [ -z "${existing}" ] || { skipped=$((skipped + 1)); continue; }
  fi
  ext="${f##*.}"
  out="${f%.*}.fixed.${ext}"  # keep the extension: ffmpeg picks the muxer from it
  meta=(-map 0 -c copy -map_metadata 0 -metadata "album_artist=${ALBUMARTIST}")
  [ "${ext}" = "mp3" ] || [ "${ext}" = "MP3" ] && meta+=(-id3v2_version 3 -write_id3v1 1)
  ffmpeg -nostdin -hide_banner -loglevel error -y -i "$f" "${meta[@]}" "$out"
  mv "$out" "$f"
  fixed=$((fixed + 1))
  echo "[*] tagged: ${f##*/}"
done < <(find "${tmp_local}" -type f -print0)

echo "[*] ${fixed} file(s) tagged, ${skipped} already had ALBUMARTIST"
[ "${fixed}" -gt 0 ] || { echo "[*] nothing to upload"; exit 0; }

echo "[*] Uploading fixed files to share:'${SHARE}' (rclone copy — no deletes)"
scp -r "${tmp_local}/." "${SERVER}:${tmp_server}/"
ssh "$SERVER" 'read -r SHARE; cd ~/src/homebase/backup && set -a && . ./.env.secret && set +a && '"$RCLONE"' copy "'"$tmp_server"'"/ homebase:"$SHARE" && rm -r "'"$tmp_server"'"' <<< "$SHARE"

echo
echo "[✓] Done. The daily Navidrome scan (04:00) re-imports the changed files"
echo "    (modtime changed). The PC's Nextcloud sync client picks them up."
