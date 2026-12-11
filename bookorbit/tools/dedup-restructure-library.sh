#!/usr/bin/env bash
set -euo pipefail

## One-time dedup + restructure of the library master (/srv/books) into the
## single Author/Title tree (plan: .kilo/plans/*-bookorbit-library-dedup-restructure.md).
## Runs ON THE SERVER against the library master; stages a new tree, swaps are manual.
##
##   ./dedup-restructure-library.sh [--apply] [SRC_DIR] [DST_DIR]
##
##   SRC_DIR  default: /srv/books      (the library master)
##   DST_DIR  default: /srv/books.new  (staging tree; must not exist / be empty)
##
## Dry-run by default: prints the census, every drop, every Unsorted file and
## every collision, writes NOTHING. --apply builds the staging tree + reports.
##
## What it does:
##   - sha256 every book-format file; identical bytes -> keep ONE copy
##     (preference: Calibre tree / magazines / comics > bundle dir > flat dir >
##     loose top-level file);
##   - metadata: EPUB OPF (stdlib zipfile/xml); Calibre dirs need none
##     (Author/Title from the path); bundle slugs inherit from the sibling
##     EPUB; loose PDFs: "Author, X - Title" heuristic against known authors;
##     anything undecidable -> Unsorted/ + CSV (NEVER guessed into an author dir);
##   - format policy: keep EPUB + PDF per book, drop mobi/azw3/azw/fb2/kepub/
##     cbz/cbr/djvu/prc/docx (user decision 2026-12-11);
##   - layout: Author/Title/Title - Author.<ext>; magazines (ct, Elektor, MagPi,
##     Magazines, Gamestar) -> Magazines/<mag>/<year>/; comics -> Comics/;
##     zip supplements co-located into the matching book dir (slug prefix),
##     unmatched -> Unsorted/;
##   - case-insensitive target-path uniqueness (Nextcloud + rclone --ignore-case);
##     editions kept side by side (user decision), disambiguated " (2)" only on
##     collision;
##   - reports in DST_DIR-reports/: dedup-report.csv, collection-tags.csv,
##     supplement-links.csv (Share Files-app URLs; host parsed from
##     ../.env.secret RCLONE_CONFIG_BOOKS_URL — host only, the token is never
##     read into the URL, printed, or stored).
##
## After --apply: swap manually (mv /srv/books /srv/books.old && mv
## /srv/books.new /srv/books), podman unshare chown 1000:1000 /srv/books,
## RESTART podman-compose@bookorbit (bind mount pins the old inode), then run
## the books sync. See docs/operations.md "Books library sync".

cd "$(dirname "$(readlink -f "$0")")"

command -v python3 >/dev/null || { echo "[ERR] python3 not found" >&2; exit 1; }

APPLY=0
if [ "${1:-}" = "--apply" ]; then APPLY=1; shift; fi
SRC="${1:-/srv/books}"
DST="${2:-/srv/books.new}"

[ -d "${SRC}" ] || { echo "[ERR] library master not found: ${SRC}" >&2; exit 1; }
if [ "${APPLY}" = 1 ] && [ -e "${DST}" ] && [ -n "$(ls -A "${DST}" 2>/dev/null)" ]; then
  echo "[ERR] destination exists and is not empty: ${DST}" >&2
  echo "      refusing to write into it (rm/move it away first)" >&2
  exit 1
fi

exec python3 - "${SRC}" "${DST}" "${APPLY}" <<'PY'
import csv
import hashlib
import os
import re
import shutil
import sys
import urllib.parse
import zipfile
import xml.etree.ElementTree as ET
from pathlib import Path

SRC, DST, APPLY = Path(sys.argv[1]), Path(sys.argv[2]), int(sys.argv[3])
REPORTS = Path(str(DST) + "-reports")

BOOK_EXT = {"epub", "pdf", "mobi", "azw3", "azw", "fb2", "kepub", "cbz", "cbr", "djvu"}
ZIP_EXT = {"zip"}
DROP_EXT = {"prc", "docx"}
KEEP_EXT = BOOK_EXT | ZIP_EXT
MAG_DIRS = {"ct", "elektor", "magpi", "magazines", "gamestar"}
COMIC_DIRS = {"unbeugsam mit asterix"}
BUNDLE_DIRS = {
    "artificialintelligence2018", "datascience2019", "devops2018",
    "functionalprogramming2018", "infrastructureandops2021", "linux2021",
    "linuxandbsdbookshelf2019", "linuxgeeks2018", "machinelearning2019",
    "makerbundle2017", "pocketreferenceguides2021", "pythonprogramming2021",
    "securityengineering2018", "securityengineering2020",
    "softwarearchitecture2023", "softwarearchitecture2025",
    "softwaredevelopment2020", "travel 2024",
}
PREF = {"calibre": 0, "magazine": 0, "comic": 0, "bundle": 1, "flat": 2, "loose": 3}
BAD_CHARS = re.compile(r"[/\x00-\x1f]")


def clean(part: str) -> str:
    part = BAD_CHARS.sub("-", part).strip().rstrip(".")
    return re.sub(r"\s+", " ", part)


def sha256(p: Path) -> str:
    h = hashlib.sha256()
    with p.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def epub_meta(p: Path):
    """(title, [creators]) from the OPF, or None."""
    try:
        with zipfile.ZipFile(p) as z:
            opf = next((n for n in z.namelist() if n.lower().endswith(".opf")), None)
            if opf is None:
                return None
            root = ET.fromstring(z.read(opf))
            title = None
            creators = []
            for el in root.iter():
                tag = el.tag.rsplit("}", 1)[-1]
                text = (el.text or "").strip()
                if not text:
                    continue
                if tag == "title" and title is None:
                    title = text
                elif tag == "creator":
                    creators.append(text)
            if title:
                return title, creators
    except (zipfile.BadZipFile, ET.ParseError, OSError):
        return None
    return None


def author_norm(names) -> str:
    out = []
    for n in names:
        n = re.sub(r"\s+", " ", n).strip()
        if "," in n:
            out.append(n)
        else:
            w = n.split()
            out.append(f"{w[-1]}, {' '.join(w[:-1])}" if len(w) > 1 else n)
    return " & ".join(out) if out else "Unknown"


def share_host() -> str:
    host = os.environ.get("SHARE_HOST", "").strip()
    if host:
        return host
    envp = Path("../.env.secret")
    if envp.is_file():
        for line in envp.read_text().splitlines():
            if line.startswith("RCLONE_CONFIG_BOOKS_URL="):
                url = line.split("=", 1)[1].strip().strip('"').strip("'")
                m = re.match(r"https?://([^/]+)/", url + "/")
                if m:
                    return m.group(1)
    return ""


# ---------------------------------------------------------------- inventory
files = sorted(p for p in SRC.rglob("*") if p.is_file() and not p.name.startswith("."))
recs = []
for p in files:
    rel = p.relative_to(SRC)
    ext = p.suffix.lower().lstrip(".")
    top = rel.parts[0].lower()
    r = {"path": p, "rel": rel, "ext": ext, "kind": None, "drop": None}
    if ext in DROP_EXT:
        r["drop"] = "format policy (prc/docx)"
    elif ext not in KEEP_EXT:
        r["drop"] = f"non-book format .{ext}"
    elif top in MAG_DIRS:
        r["kind"] = "magazine"
    elif top in COMIC_DIRS:
        r["kind"] = "comic"
    elif top in BUNDLE_DIRS:
        r["kind"] = "bundle"
    elif len(rel.parts) == 1:
        r["kind"] = "loose"
    elif len(rel.parts) == 2:
        r["kind"] = "flat"
    elif len(rel.parts) == 3:
        r["kind"] = "calibre"
    else:
        r["kind"] = "deep"
    recs.append(r)

kept = [r for r in recs if r["drop"] is None]

# ---------------------------------------------------------------- sha256 dedup
for r in kept:
    r["sha"] = sha256(r["path"])
by_sha = {}
for r in kept:
    by_sha.setdefault(r["sha"], []).append(r)
for sha, group in by_sha.items():
    if len(group) < 2:
        continue
    group.sort(key=lambda r: (PREF[r["kind"]], len(str(r["rel"])), str(r["rel"])))
    for dup in group[1:]:
        dup["drop"] = f"exact duplicate of '{group[0]['rel']}' (sha256 {sha[:12]})"
kept = [r for r in kept if r["drop"] is None]

# ---------------------------------------------------------------- metadata
calibre_authors = {r["rel"].parts[0] for r in kept if r["kind"] == "calibre"}
# EPUB metadata cache over ALL records (pre-dedup): a deduped EPUB sibling must
# still provide metadata to the kept PDF/MOBI/AZW3 twin (bundle dirs repeat
# identical books across bundles).
epub_cache = {}
for r in recs:
    if r["ext"] == "epub" and r["kind"] in ("bundle", "flat", "loose"):
        key = (r["rel"].parent, r["path"].stem)
        if key not in epub_cache:
            epub_cache[key] = epub_meta(r["path"])

for r in kept:
    rel, ext = r["rel"], r["ext"]
    r["author"] = r["title"] = None
    if r["kind"] == "calibre":
        r["author"], r["title"] = clean(rel.parts[0]), clean(rel.parts[1])
    elif r["kind"] in ("bundle", "flat", "loose"):
        if ext == "epub":
            meta = epub_cache.get((rel.parent, r["path"].stem))
            if meta:
                r["author"], r["title"] = author_norm(meta[1]), clean(meta[0])
        elif ext in BOOK_EXT:
            meta = epub_cache.get((rel.parent, r["path"].stem))
            if meta:
                r["author"], r["title"] = author_norm(meta[1]), clean(meta[0])
            elif r["kind"] == "loose" and ext == "pdf" and " - " in r["path"].stem:
                x, y = r["path"].stem.split(" - ", 1)
                if x.strip() in calibre_authors or "," in x:
                    r["author"], r["title"] = clean(x), clean(y)

# format policy: per (author,title) keep epub+pdf; if a book has NEITHER
# (mobi-only Calibre books), keep the best remaining format — never delete a
# book entirely. prc/docx are always dropped (BookOrbit cannot display them).
FMT_PRIORITY = ["epub", "pdf", "azw3", "mobi", "fb2", "kepub", "cbz", "cbr", "djvu", "azw"]
books = {}
for r in kept:
    if r["author"] and r["title"] and r["ext"] in BOOK_EXT:
        books.setdefault((r["author"].lower(), r["title"].lower()), []).append(r)
for _key, group in books.items():
    exts = {r["ext"] for r in group}
    keep_exts = {e for e in exts if e in ("epub", "pdf")}
    if not keep_exts:
        keep_exts = {next(e for e in FMT_PRIORITY if e in exts)}
    for r in group:
        if r["ext"] not in keep_exts:
            r["drop"] = f"format policy (.{r['ext']}, kept {'/'.join(sorted(keep_exts))})"
kept = [r for r in kept if r["drop"] is None]

# ---------------------------------------------------------------- targets
lower_dirs, lower_files, collisions, warns = {}, {}, [], []


def unique_dir(d: Path) -> Path:
    key, cand = str(d).lower(), d
    n = 2
    while key in lower_dirs and lower_dirs[key] != str(d):
        cand = Path(f"{d} ({n})")
        key = str(cand).lower()
        n += 1
    if key in lower_dirs and lower_dirs[key] != str(d):
        collisions.append(f"dir collision unresolved: {d}")
    lower_dirs[key] = str(d)
    return cand


def unique_file(d: Path, name: str) -> Path:
    stem, dot, suf = name.rpartition(".")
    cand, n = d / name, 2
    while str(cand).lower() in lower_files:
        cand = d / f"{stem} ({n}).{suf}"
        n += 1
    lower_files[str(cand).lower()] = True
    return cand


plan, tags, links = [], [], []
for r in sorted(kept, key=lambda r: str(r["rel"])):
    rel, ext = r["rel"], r["ext"]
    if r["drop"]:
        continue
    if r["kind"] == "magazine":
        target = Path("Magazines") / Path(*rel.parts)
    elif r["kind"] == "comic":
        target = Path("Comics") / Path(*rel.parts)
    elif r["author"] and r["title"] and ext in BOOK_EXT:
        d = unique_dir(Path(clean(r["author"])) / clean(r["title"]))
        target = unique_file(d, clean(f"{r['title']} - {r['author']}.{ext}"))
        if r["kind"] in ("bundle", "flat", "loose"):
            bundle = rel.parts[0] if r["kind"] != "loose" else "loose"
            tags.append([str(d), bundle])
    elif ext == "zip":
        d = None
        if r["kind"] in ("bundle", "flat"):
            for cand in sorted(books.values(), key=lambda g: str(g[0]["rel"])):
                for b in cand:
                    if b["rel"].parent == rel.parent and \
                            r["path"].stem.lower().startswith(b["path"].stem.lower()):
                        d = Path(clean(b["author"])) / clean(b["title"])
                        break
                if d:
                    break
        if d is None:
            target = Path("Unsorted") / "__".join(rel.parts)
        else:
            target = unique_file(d, clean(r["path"].name))
            links.append([str(d), str(target), r["path"].stem])
    else:
        target = Path("Unsorted") / "__".join(rel.parts)
    r["target"] = target
    if len(str(DST / target)) > 200:
        warns.append(f"path >200 chars: {target}")
    plan.append(r)

# ---------------------------------------------------------------- report
drops = [r for r in recs if r["drop"]]
unsorted = [r for r in plan if str(r["target"]).startswith("Unsorted")]
kinds = {}
for r in plan:
    kinds[r["kind"]] = kinds.get(r["kind"], 0) + 1

print(f"=== {'APPLY' if APPLY else 'DRY-RUN (nothing written)'} ===")
print(f"source: {SRC}\nstaging: {DST}")
print(f"files: {len(files)} scanned, {len(plan)} planned, {len(drops)} dropped")
for k in sorted(kinds):
    print(f"  {k:9s} {kinds[k]:5d} files")
print(f"dropped: {len(drops)}  unsorted: {len(unsorted)}  collisions: {len(collisions)}")
print("\ndrops:")
for r in drops:
    print(f"  - {r['rel']}: {r['drop']}")
print("\nUnsorted (manual pass needed):")
for r in unsorted:
    print(f"  - {r['rel']} -> {r['target']}")
if collisions:
    print("\ncollisions:")
    for c in collisions:
        print(f"  - {c}")
if warns:
    print("\nwarnings:")
    for w in warns:
        print(f"  - {w}")

if not APPLY:
    print("\nre-run with --apply to build the staging tree")
    sys.exit(0)

if collisions:
    print("\n[ERR] unresolved collisions — fix and re-run")
    sys.exit(1)

DST.mkdir(parents=True, exist_ok=True)
REPORTS.mkdir(parents=True, exist_ok=True)
for r in plan:
    t = DST / r["target"]
    t.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(r["path"], t)

with (REPORTS / "dedup-report.csv").open("w", newline="", encoding="utf-8") as fh:
    w = csv.writer(fh)
    w.writerow(["action", "path", "reason", "sha256", "target"])
    for r in sorted(recs, key=lambda r: str(r["rel"])):
        w.writerow(["drop" if r["drop"] else "keep", r["rel"], r["drop"] or "",
                    r.get("sha", ""), r.get("target", "")])
with (REPORTS / "collection-tags.csv").open("w", newline="", encoding="utf-8") as fh:
    w = csv.writer(fh)
    w.writerow(["book_dir", "collection"])
    w.writerows(sorted(set(map(tuple, tags))))
host = share_host()
with (REPORTS / "supplement-links.csv").open("w", newline="", encoding="utf-8") as fh:
    w = csv.writer(fh)
    w.writerow(["book_dir", "zip_path", "share_url"])
    for d, z, _stem in sorted(set(map(tuple, links))):
        url = ""
        if host:
            url = (f"https://{host}/index.php/apps/files/?dir="
                   + urllib.parse.quote(f"/Sync/Books/{z}"))
        w.writerow([d, z, url])

print(f"\n[+] staged {len(plan)} files -> {DST}")
print(f"[+] reports: {REPORTS}/")
print("[!] next: swap (mv /srv/books /srv/books.old && mv /srv/books.new /srv/books),")
print("    podman unshare chown 1000:1000 /srv/books, RESTART podman-compose@bookorbit,")
print("    run the books sync, rescan in-app. See docs/operations.md.")
PY
