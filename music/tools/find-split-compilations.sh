#!/usr/bin/env bash
set -euo pipefail

## Detect compilation albums that split into one album per track: groups of
## files sharing an ALBUM name (folder name when the tag is absent — players
## fall back to it) with >=2 distinct ARTIST and no ALBUMARTIST (TPE2), so
## ALBUM+ALBUMARTIST grouping (Nextcloud Music, Symfonium, …) falls back to
## the per-track artist.
## PARTIAL = some files of the album have ALBUMARTIST and some don't; the
## ones without split off.
##
## Runs ffprobe over a LOCAL library copy — use the Nextcloud sync replica,
## never the WebDAV share (14k files over WebDAV is hours).
##
## Output: one line per suspect album, TAB-separated:
##   SPLIT|PARTIAL <share-folder> <album> <artist-count> <missing-count> <dominant-artist>
## The share folder is ready for fix-album-artist.sh. The dominant artist is
## the most frequent ARTIST; use it as the album artist when it covers >50%
## of the tracks (solo artist + features), "Various Artists" otherwise.
##
## Usage:
##   ./find-split-compilations.sh ~/Nextcloud/Music

ROOT="${1:?usage: find-split-compilations.sh <library-root, e.g. ~/Nextcloud/Music>}"
[ -d "$ROOT" ] || { echo "[ERR] not a directory: $ROOT" >&2; exit 1; }
command -v ffprobe >/dev/null || { echo "[ERR] ffprobe not found" >&2; exit 1; }

probe() {
  find "$ROOT" -type f \
    \( -iname '*.mp3' -o -iname '*.flac' -o -iname '*.m4a' -o -iname '*.ogg' \
       -o -iname '*.opus' -o -iname '*.wav' -o -iname '*.wma' \
       -o -iname '*.aif' -o -iname '*.aiff' \) -print0 |
    xargs -0 -P "$(nproc)" -I{} sh -c '
      f="$1"
      tags=$(ffprobe -hide_banner -loglevel error -show_entries \
        format_tags=artist,album_artist,album -of default=nw=1 "$f" 2>/dev/null || true)
      a=$(printf "%s" "$tags" | sed -n "s/^TAG:artist=//p" | sort -u | paste -sd, -)
      b=$(printf "%s" "$tags" | sed -n "s/^TAG:album_artist=//p" | sort -u | paste -sd, -)
      l=$(printf "%s" "$tags" | sed -n "s/^TAG:album=//p" | head -1)
      printf "%s\t%s\t%s\t%s\n" "$f" "$a" "$b" "$l"
    ' _ {}
}

probe | awk -F'\t' -v root="$ROOT" '
  {
    file = $1; artist = $2; albumartist = $3; album = $4
    dir = file; sub(/\/[^\/]*$/, "", dir)
    rel = dir; sub("^" root "/?", "", rel)
    key = dir "\t" (album != "" ? album : gensub(/.*\//, "", 1, dir))
    artists[key, artist] = 1
    if (artist != "") acount[key, artist]++
    if (artist == "") noartist[key]++
    if (albumartist != "") hasaa[key]++
    else noaa[key]++
    nfiles[key]++
    seen[key] = 1
  }
  END {
    for (key in seen) {
      split(key, k, "\t")
      na = 0; dom = ""; domn = 0
      for (idx in acount) {
        split(idx, p, SUBSEP)
        if (p[1] != key) continue
        na++
        if (acount[idx] > domn) { domn = acount[idx]; dom = p[2] }
      }
      if (na < 2) continue
      share = k[1]
      sub(/^.*\/Music\//, "Music/", share)
      aa = (domn * 2 > nfiles[key]) ? dom : "Various Artists"
      if (hasaa[key] == 0)
        printf "SPLIT\t%s\t%s\t%d\t%d\t%s\n", share, k[2], na, nfiles[key], aa
      else if (noaa[key] > 0)
        printf "PARTIAL\t%s\t%s\t%d\t%d\t%s\n", share, k[2], na, noaa[key], aa
    }
  }
' | sort -f -t "$(printf '\t')" -k2
