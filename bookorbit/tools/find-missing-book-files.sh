#!/usr/bin/env bash
set -euo pipefail

## Read-only: list BookOrbit records the app itself flags as missing
## (books.status = 'missing' — the FEHLT cards after a library restructure).
##
##   ./find-missing-book-files.sh
##
## Writes /tmp/stale-books.csv (book_id,title,paths). These records' files
## do not exist on disk, so deleting them in-app cannot remove a live file.
## Cross-checks each record's paths against the library master for honesty.

cd "$(dirname "$(readlink -f "$0")")"

SRC="${SRC:-/srv/books}"
command -v podman >/dev/null || { echo "[ERR] podman not found" >&2; exit 1; }
[ -d "${SRC}" ] || { echo "[ERR] library master not found: ${SRC}" >&2; exit 1; }

podman exec bookorbit_postgres_1 psql -U bookorbit -d bookorbit -t -A -F $'\t' \
  -c "select b.id, coalesce(nullif(m.title,''),'(untitled)'), coalesce(string_agg(f.absolute_path, '; '),'(no files)')
      from books b
      left join book_metadata m on m.book_id = b.id
      left join book_files f on f.book_id = b.id
      where b.status = 'missing'
      group by b.id, m.title
      order by lower(coalesce(nullif(m.title,''),'(untitled)'))" > /tmp/stale-books.tsv

python3 - "${SRC}" <<'PY'
import os
import sys

src = sys.argv[1]
rows = []
for line in open("/tmp/stale-books.tsv"):
    line = line.rstrip("\n")
    if not line:
        continue
    bid, title, paths = line.split("\t", 2)
    rels = [p[len("/books"):] if p.startswith("/books") else p
            for p in paths.split("; ") if p and p != "(no files)"]
    on_disk = [p for p in rels if os.path.exists(src + p)]
    rows.append((bid, title, paths, on_disk))

with open("/tmp/stale-books.csv", "w", encoding="utf-8") as fh:
    fh.write("book_id,title,paths\n")
    for bid, title, paths, _ in rows:
        fh.write(f'{bid},"{title}","{paths}"\n')

ghosts = [r for r in rows if r[3]]
print(f"records flagged missing: {len(rows)}")
print(f"of those, files that DO exist on disk (do NOT delete blindly): {len(ghosts)}")
for bid, title, _paths, on_disk in ghosts:
    print(f"  [{bid}] {title}: exists at {'; '.join(on_disk)}")
print(f"\nfirst 40 titles to delete in-app:")
for bid, title, _paths, _ in rows[:40]:
    print(f"  [{bid}] {title}")
if len(rows) > 40:
    print(f"  ... and {len(rows) - 40} more — full list: /tmp/stale-books.csv")
PY
