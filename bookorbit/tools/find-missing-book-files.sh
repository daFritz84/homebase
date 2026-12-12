#!/usr/bin/env bash
set -euo pipefail

## Read-only: list BookOrbit records whose files no longer exist on disk
## (the "FEHLT/missing" cards after a library restructure).
##
##   ./find-missing-book-files.sh [SRC_DIR]
##
##   SRC_DIR  default: /srv/books  (library master; the app sees it as /books)
##
## Prints per-book status and writes /tmp/stale-books.csv (book_id,title,paths)
## for books where EVERY file is gone (safe to delete in-app: the record's
## files do not exist, so an in-app delete cannot remove a live file).
## Books with SOME files gone are listed as partial (inspect in-app).

cd "$(dirname "$(readlink -f "$0")")"

SRC="${1:-/srv/books}"
command -v podman >/dev/null || { echo "[ERR] podman not found" >&2; exit 1; }
[ -d "${SRC}" ] || { echo "[ERR] library master not found: ${SRC}" >&2; exit 1; }

podman exec bookorbit_postgres_1 psql -U bookorbit -d bookorbit -t -A -F $'\t' \
  -c "select f.book_id, coalesce(nullif(b.title,''),'(untitled)'), f.absolute_path
      from book_files f join books b on b.id = f.book_id
      order by f.book_id" > /tmp/bookorbit-files.tsv

python3 - "${SRC}" <<'PY'
import collections
import os
import sys

src = sys.argv[1]
books = collections.defaultdict(list)
for line in open("/tmp/bookorbit-files.tsv"):
    line = line.rstrip("\n")
    if not line:
        continue
    bid, title, path = line.split("\t", 2)
    rel = path[len("/books"):] if path.startswith("/books") else path
    books[int(bid)].append((title, path, os.path.exists(src + rel)))

stale = {bid: v for bid, v in books.items() if not any(ok for _, _, ok in v)}
partial = {bid: v for bid, v in books.items()
           if any(ok for _, _, ok in v) and not all(ok for _, _, ok in v)}

with open("/tmp/stale-books.csv", "w", encoding="utf-8") as fh:
    for bid, v in sorted(stale.items()):
        fh.write(f'{bid},"{v[0][0]}","{"; ".join(p for _, p, _ in v)}"\n')

print(f"books in DB: {len(books)}")
print(f"stale (ALL files missing -> FEHLT, safe to delete in-app): {len(stale)}")
print(f"partial (some files missing -> inspect in-app): {len(partial)}")
print(f"healthy: {sum(1 for v in books.values() if all(ok for _, _, ok in v))}")
print("\nstale titles (first 40):")
for bid, v in sorted(stale.items(), key=lambda kv: kv[1][0][0].lower())[:40]:
    print(f"  [{bid}] {v[0][0]}")
if len(stale) > 40:
    print(f"  ... and {len(stale) - 40} more — full list: /tmp/stale-books.csv")
if partial:
    print("\npartial books:")
    for bid, v in sorted(partial.items(), key=lambda kv: kv[1][0][0].lower()):
        missing = "; ".join(p for _, p, ok in v if not ok)
        print(f"  [{bid}] {v[0][0]}: missing {missing}")
print("\nfull list: /tmp/stale-books.csv")
PY
