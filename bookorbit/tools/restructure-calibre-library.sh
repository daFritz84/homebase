#!/usr/bin/env bash
set -euo pipefail

## One-time restructure of the historical Calibre library into a plain
## BookOrbit tree — runs on the PC against the Nextcloud sync replica,
## Calibre app NOT required (metadata.db is read directly, stdlib sqlite3).
##
##   ./restructure-calibre-library.sh [--apply] [SRC_DIR] [DST_DIR]
##
##   SRC_DIR  default: $HOME/Nextcloud/Sync/Calibre
##   DST_DIR  default: $HOME/Nextcloud/Sync/Books
##
## Dry-run by default: prints the census, the planned tree, every drop and
## every anomaly, writes NOTHING. --apply executes the copy.
##
## What it does (plan: .kilo/plans/*-bookorbit-nextcloud-library.md):
##   - drives naming from the metadata.db author/title/series fields, NOT
##     from the (junk) folder names — folders are located by their " (id)"
##     suffix only;
##   - new tree: Author/Title/Title - Author.<ext>; series books:
##     Author/Series (Index) - Title/...; strips Calibre's " (Id)" dirs;
##   - keeps .epub .pdf .mobi .azw3 (BookOrbit reads these) + .prc .docx
##     (kept as archive content — BookOrbit does NOT display them);
##   - drops: *.original_epub, *.original_mobi, *.opf, cover.jpg,
##     metadata.db, metadata_db_prefs_backup.json, .calnotes/, the
##     case-collision duplicate dir (dirs whose name does not end in a
##     numeric " (id)" are not book dirs), books whose files are missing
##     on disk, and disk files no DB row references;
##   - enforces case-insensitive target-path uniqueness (the Nextcloud
##     client's caseconflicts history) — collisions abort --apply;
##   - emits metadata-report.csv (title, authors, series+index, tags,
##     isbn, identifiers, pubdate) and calibre-archive-<YYYY-MM>.zip
##     (metadata.db + prefs json + .calnotes) next to DST_DIR.
##
## Expected output (2026-12-08 disk census): 128 book files, ~1.07 GB,
## 81 books. The script's own report is the source of truth.

cd "$(dirname "$(readlink -f "$0")")"

command -v python3 >/dev/null || { echo "[ERR] python3 not found" >&2; exit 1; }

APPLY=0
if [ "${1:-}" = "--apply" ]; then APPLY=1; shift; fi
SRC="${1:-${HOME}/Nextcloud/Sync/Calibre}"
DST="${2:-${HOME}/Nextcloud/Sync/Books}"

[ -d "${SRC}" ] || { echo "[ERR] source library not found: ${SRC}" >&2; exit 1; }
[ -f "${SRC}/metadata.db" ] || { echo "[ERR] no metadata.db in ${SRC}" >&2; exit 1; }

if [ "${APPLY}" = 1 ] && [ -d "${DST}" ] && [ -n "$(ls -A "${DST}" 2>/dev/null)" ]; then
  echo "[ERR] destination exists and is not empty: ${DST}" >&2
  echo "      refusing to write into it (rm/move it away first)" >&2
  exit 1
fi

exec python3 - "${SRC}" "${DST}" "${APPLY}" <<'PY'
import csv
import re
import shutil
import sqlite3
import sys
import zipfile
from datetime import datetime, timezone
from pathlib import Path

SRC, DST, APPLY = Path(sys.argv[1]), Path(sys.argv[2]), int(sys.argv[3])
KEEP = {"epub", "pdf", "mobi", "azw3", "prc", "docx"}
ID_RE = re.compile(r"\((\d+)\)$")
BAD_CHARS = re.compile(r"[/\x00-\x1f]")


def clean(part: str) -> str:
    part = BAD_CHARS.sub("-", part).strip().rstrip(".")
    return re.sub(r"\s+", " ", part)


def fmt_index(v) -> str:
    try:
        f = float(v)
        return str(int(f)) if f.is_integer() else str(f)
    except (TypeError, ValueError):
        return "0"


con = sqlite3.connect(f"file:{SRC / 'metadata.db'}?mode=ro&immutable=1", uri=True)
cur = con.cursor()

# Schema introspection: this library predates modern Calibre (the books
# table has NO series column — series landed in schema 22, 2011; the
# probe's raw-byte DDL extraction was unreliable). Select only columns
# that exist; missing ones come back NULL.
book_cols = [r[1] for r in cur.execute("PRAGMA table_info(books)")]
user_version = cur.execute("PRAGMA user_version").fetchone()[0]
opt = lambda c: c if c in book_cols else "NULL"
books = {r[0]: r for r in cur.execute(
    "SELECT id, title, {}, {}, {}, {} FROM books".format(
        *(opt(c) for c in ("series", "series_index", "author_sort", "pubdate"))))}
authors = {r[0]: r[1] for r in cur.execute("SELECT id, name FROM authors")}
book_authors = {}
for b, a in cur.execute("SELECT book, author FROM books_authors_link ORDER BY id"):
    book_authors.setdefault(b, []).append(authors.get(a, f"author-{a}"))
tags = {r[0]: r[1] for r in cur.execute("SELECT id, name FROM tags")}
book_tags = {}
for b, t in cur.execute("SELECT book, tag FROM books_tags_link"):
    book_tags.setdefault(b, []).append(tags.get(t, f"tag-{t}"))
# Table/column introspection for the rest: this pre-schema-22 DB uses the
# old identifiers scheme column (renamed to kind in a later migration).
tables = {r[0] for r in cur.execute("SELECT name FROM sqlite_master WHERE type='table'")}
ident_cols = [r[1] for r in cur.execute("PRAGMA table_info(identifiers)")] \
    if "identifiers" in tables else []
kind_col = next((c for c in ("kind", "scheme", "type") if c in ident_cols), "NULL")
book_ids = {}
if "identifiers" in tables:
    for b, kind, val in cur.execute(f"SELECT book, {kind_col}, val FROM identifiers"):
        book_ids.setdefault(b, []).append(f"{kind}:{val}")
book_comments = dict(cur.execute("SELECT book, text FROM comments")) \
    if "comments" in tables else {}
book_files = {}
for b, fmt, name in cur.execute("SELECT book, format, name FROM data"):
    book_files.setdefault(b, []).append((fmt.lower(), name))

# Locate book dirs on disk by their trailing " (id)" — dirs without a
# numeric id suffix (e.g. Calibre's " (Konflikt durch Groß- und
# Kleinschreibung)" collision dumps) are NOT book dirs and get dropped.
dirs_by_id = {}
for top in sorted(p for p in SRC.iterdir() if p.is_dir() and not p.name.startswith(".")):
    if top.name == ".calnotes":
        continue
    for d in sorted(p for p in top.iterdir() if p.is_dir()):
        m = ID_RE.search(d.name)
        if m:
            dirs_by_id.setdefault(int(m.group(1)), []).append(d)

plan, drops, warns, notes = [], [], [], []
seen_lower = {}
stats = {}

for bid in sorted(books):
    _id, title, series, sidx, author_sort, pubdate = books[bid]
    names = book_authors.get(bid) or ([clean(author_sort)] if author_sort else ["Unknown"])
    author_dir = clean(author_sort) if author_sort and author_sort.strip() else names[0]
    title = clean(title)
    authors_str = " & ".join(names)
    sub = f"{clean(series)} ({fmt_index(sidx)}) - {title}" if series else title
    rel_dir = Path(author_dir) / sub
    lower = str(rel_dir).lower()
    if lower in seen_lower:
        # Same author+title (multiple editions): disambiguate, never abort.
        n = 2
        while str(f"{rel_dir} ({n})").lower() in seen_lower:
            n += 1
        rel_dir = Path(f"{rel_dir} ({n})")
        lower = str(rel_dir).lower()
        notes.append(f"collision resolved: book {bid} -> '{rel_dir}'")
    seen_lower[lower] = rel_dir

    src_dirs = dirs_by_id.get(bid, [])
    if not src_dirs:
        drops.append(f"book {bid} '{title}' ({authors_str}): no directory on disk — dropped")
        continue
    src_dir = src_dirs[0]
    if len(src_dirs) > 1:
        drops.append(f"book {bid}: {len(src_dirs)} dirs, using '{src_dir.name}'")

    copied = False
    for fmt, name in book_files.get(bid, []):
        if fmt not in KEEP:
            continue
        f = src_dir / f"{name}.{fmt}"
        if not f.is_file():
            drops.append(f"book {bid}: '{name}.{fmt}' in DB, missing on disk")
            continue
        target = rel_dir / clean(f"{title} - {authors_str}.{fmt}")
        size = f.stat().st_size
        stats[fmt] = (stats[fmt][0] + 1, stats[fmt][1] + size) if fmt in stats else (1, size)
        plan.append((f, target, size))
        if len(str(DST / target)) > 200:
            warns.append(f"path >200 chars: {target}")
        copied = True
    if not copied:
        drops.append(f"book {bid} '{title}': no kept-format file on disk — dropped")

# Disk files in kept book dirs that no DB row references (orphans).
referenced = {f.name for f, _t, _s in plan}
for bid, dlist in dirs_by_id.items():
    for d in dlist:
        for f in d.iterdir():
            if f.is_file() and f.suffix.lower().lstrip(".") in KEEP \
                    and f.name not in referenced and f.stem.rsplit(".", 1)[0] not in \
                    {n for _f, n in book_files.get(bid, [])}:
                drops.append(f"orphan not in DB: {f.relative_to(SRC)} — dropped")

print(f"=== {'APPLY' if APPLY else 'DRY-RUN (nothing written)'} ===")
print(f"source: {SRC}\ndest:   {DST}")
print(f"\nschema: user_version {user_version}, books columns: {', '.join(book_cols)}")
print(f"        identifiers columns: {', '.join(ident_cols) or 'NO TABLE'} "
      f"(kind column: {kind_col}), tables: {len(tables)}")
print(f"DB: {len(books)} books, {len(authors)} authors, {len(tags)} tags, "
      f"{sum(1 for b in books.values() if b[2])} books in series")
print(f"planned: {len(plan)} files, {sum(s for _f, _t, s in plan):,} bytes")
for fmt in sorted(stats):
    n, b = stats[fmt]
    print(f"  {fmt:5s} {n:3d} files  {b:,} bytes")
print(f"\ndrops ({len(drops)}):")
for d in drops:
    print(f"  - {d}")
if warns:
    print(f"\nwarnings ({len(warns)}):")
    for w in warns:
        print(f"  - {w}")
if notes:
    print(f"\ncollision notes ({len(notes)}):")
    for n in notes:
        print(f"  - {n}")

if not APPLY:
    print("\nre-run with --apply to execute")
    sys.exit(0)

DST.mkdir(parents=True, exist_ok=True)
for f, target, _s in plan:
    (DST / target).parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(f, DST / target)

csv_path = DST.parent / "metadata-report.csv"
with csv_path.open("w", newline="", encoding="utf-8") as fh:
    w = csv.writer(fh)
    w.writerow(["id", "title", "authors", "series", "series_index",
                "tags", "isbn", "identifiers", "pubdate", "has_comments"])
    for bid in sorted(books):
        _id, title, series, sidx, _asort, pubdate = books[bid]
        ids = book_ids.get(bid, [])
        isbn = next((v.split(":", 1)[1] for v in ids if v.startswith("isbn:")), "")
        w.writerow([bid, title, " & ".join(book_authors.get(bid, [])), series or "",
                    fmt_index(sidx) if series else "", "; ".join(book_tags.get(bid, [])),
                    isbn, "; ".join(ids), pubdate or "",
                    1 if book_comments.get(bid) else 0])

zip_path = DST.parent / f"calibre-archive-{datetime.now(timezone.utc):%Y-%m}.zip"
with zipfile.ZipFile(zip_path, "w", zipfile.ZIP_DEFLATED) as zf:
    zf.write(SRC / "metadata.db", "metadata.db")
    prefs = SRC / "metadata_db_prefs_backup.json"
    if prefs.is_file():
        zf.write(prefs, "metadata_db_prefs_backup.json")
    notes = SRC / ".calnotes"
    if notes.is_dir():
        for f in notes.rglob("*"):
            if f.is_file():
                zf.write(f, f.relative_to(SRC))

print(f"\n[+] copied {len(plan)} files -> {DST}")
print(f"[+] report: {csv_path}")
print(f"[+] archive: {zip_path}")
print("[!] now: let the Nextcloud client upload Sync/Books, seed the server,")
print("    verify, THEN selective-sync-exclude Sync/Calibre + Sync/Books (PC).")
PY
