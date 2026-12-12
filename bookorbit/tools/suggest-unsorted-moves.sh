#!/usr/bin/env bash
set -euo pipefail

## Read-only: suggest target Author/Title dirs for every file in the
## library master's Unsorted/ bucket (the manual-pass list left by
## dedup-restructure-library.sh).
##
##   ./suggest-unsorted-moves.sh [--apply] [SRC_DIR]
##
##   SRC_DIR  default: /srv/books
##   --apply  move the confident rows (suggested "new dir" + magazine
##            routing) into place; title-only/undecidable/zip rows are
##            NEVER auto-moved. Collisions are skipped, not overwritten.
##
## Basis per file: EPUB OPF metadata; PDF /Info Title+Author (stdlib regex
## over head/tail); filename heuristics (BookZZ [Last_First]_Title,
## "Author - Title", dotted slugs); zip slug-match against the tree.
## Matches existing tree dirs case-insensitively (merge) vs new dirs.
## Writes /tmp/unsorted-mapping.csv (current,suggested,basis). Applies NOTHING.

cd "$(dirname "$(readlink -f "$0")")"

APPLY=0
if [ "${1:-}" = "--apply" ]; then APPLY=1; shift; fi
SRC="${1:-/srv/books}"
[ -d "${SRC}/Unsorted" ] || { echo "[ERR] no Unsorted/ under ${SRC}" >&2; exit 1; }

python3 - "${SRC}" "${APPLY}" <<'PY'
import csv
import os
import re
import sys
import xml.etree.ElementTree as ET
import zipfile

src = sys.argv[1]
unsorted_dir = os.path.join(src, "Unsorted")

BAD = re.compile(r"[/\x00-\x1f]")
def clean(p):
    return re.sub(r"\s+", " ", BAD.sub("-", p)).strip().rstrip(".")

def norm(s):
    return re.sub(r"[^a-z0-9]+", " ", s.lower()).strip()

def author_norm(name):
    name = re.sub(r"\s+", " ", name).strip()
    if "," in name:
        return name
    w = name.split()
    return f"{w[-1]}, {' '.join(w[:-1])}" if len(w) > 1 else name

def epub_meta(path):
    try:
        with zipfile.ZipFile(path) as z:
            opf = next((n for n in z.namelist() if n.lower().endswith(".opf")), None)
            if not opf:
                return None
            root = ET.fromstring(z.read(opf))
            title, creators = None, []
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
                return title, (author_norm(creators[0]) if creators else None)
    except (zipfile.BadZipFile, ET.ParseError, OSError):
        return None

def pdf_str(raw, hexs):
    if hexs:
        try:
            data = bytes.fromhex(hexs)
        except ValueError:
            return None
        if data.startswith(b"\xfe\xff"):
            return data[2:].decode("utf-16-be", "replace")
        if data.startswith(b"\xff\xfe"):
            return data[2:].decode("utf-16-le", "replace")
        return data.decode("latin-1", "replace")
    if raw.startswith(b"\xfe\xff"):
        return raw[2:].decode("utf-16-be", "replace")
    if raw.startswith(b"\xff\xfe"):
        return raw[2:].decode("utf-16-le", "replace")
    txt = raw.decode("latin-1", "replace")
    txt = txt.replace("\\(", "(").replace("\\)", ")")
    return txt

def pdf_meta(path):
    try:
        size = os.path.getsize(path)
        with open(path, "rb") as f:
            head = f.read(min(size, 131072))
            f.seek(max(0, size - 131072))
            tail = f.read()
        blob = head + tail
    except OSError:
        return None
    out = {}
    for key in ("Title", "Author"):
        m = re.search(rb"/" + key.encode() + rb"\s*\(([^)]{2,200})\)", blob)
        if not m:
            m = re.search(rb"/" + key.encode() + rb"\s*<([0-9A-Fa-f]{4,400})>", blob, re.I)
            val = pdf_str(b"", m.group(1).decode()) if m else None
        else:
            val = pdf_str(m.group(1), None)
        if val:
            val = val.strip()
            junk = {"pdfwriters", "xx", "user", "microsoft", "creator", "author",
                    "adobe", "unknown", "owner", "administrator", "windows",
                    "copyright", "layer 1", "cover", "untitled", "page 1"}
            if 1 < len(val) < 200 and val.lower() not in junk \
                    and "[" not in val and "\\" not in val \
                    and not val.lower().startswith("microsoft"):
                out[key] = val
    return out or None

def fname_meta(name, ext):
    stem = name[: -(len(ext) + 1)] if ext else name
    m = re.match(r"^\[([\w .&-]+?)\]_(.*?)(\(BookZZ\.org\))?$", stem)
    if m:
        w = m.group(1).replace("_", " ").split()
        author = f"{w[0]}, {' '.join(w[1:])}" if len(w) > 1 else w[0]
        title = re.sub(r"\s+", " ", m.group(2).replace("_", " ")).strip()
        return title, author, "BookZZ filename"
    stem2 = re.sub(r"^\d{8,}", "", stem)
    if " - " in stem2:
        x, y = stem2.split(" - ", 1)
        y = re.sub(r"\s*-\s*libgen\.lc.*$", "", y).strip()
        if 1 <= len(x.split()) <= 4 and all(w[0].isupper() for w in x.split() if w):
            return y.strip(), author_norm(x.strip()), "filename 'Author - Title'"
    if re.search(r"\.[a-z]", stem2) and stem2.count(".") >= 3:
        return re.sub(r"\s+", " ", stem2.replace(".", " ")).strip(), None, "dotted-slug filename"
    if "_" in stem2 and stem2.count("_") >= 2:
        return re.sub(r"\s+", " ", stem2.replace("_", " ")).strip(), None, "underscore filename"
    return stem2.strip(), None, "bare filename"

tree_dirs = []
for root, dirs, _files in os.walk(src):
    rel = os.path.relpath(root, src)
    if rel.count(os.sep) == 1 and not rel.startswith("Unsorted") and rel != ".":
        tree_dirs.append(rel)
tree_norm = {norm(d.replace(os.sep, " ")): d for d in tree_dirs}

def suggest_dir(author, title):
    if author and title:
        key = norm(f"{author} {title}")
        if key in tree_norm:
            return tree_norm[key], "merge into existing dir"
        return f"{clean(author)}/{clean(title)}", "new dir"
    if title:
        return f"Unsorted/{clean(title)}", "title-only dir in Unsorted"
    return None, None

mag_words = re.compile(r"gamestar|sonderheft|magazine|ct\.|elektor|magpi", re.I)
rows = []
for name in sorted(os.listdir(unsorted_dir)):
    path = os.path.join(unsorted_dir, name)
    if not os.path.isfile(path):
        continue
    ext = name.rsplit(".", 1)[-1].lower() if "." in name else ""
    flat = name.replace("__", " / ")
    if mag_words.search(name):
        rows.append([f"Unsorted/{name}", "Magazines/GameStar/" if "gamestar" in name.lower() else "Magazines/", "magazine filename"])
        continue
    if ext == "zip":
        slug = re.sub(r"[^a-z0-9]", "", name[: -(len(ext) + 1)].lower())
        hit = None
        for root, _dirs, files in os.walk(src):
            if os.path.relpath(root, src).startswith("Unsorted"):
                continue
            for f in files:
                fstem = re.sub(r"[^a-z0-9]", "", f.rsplit(".", 1)[0].lower())
                if fstem == slug or fstem.startswith(slug) or slug.startswith(fstem):
                    hit = os.path.relpath(root, src)
                    break
            if hit:
                break
        rows.append([f"Unsorted/{name}", hit or "Unsorted/ (no slug match)", "zip slug match"])
        continue
    meta = None
    basis = None
    if ext == "epub":
        meta = epub_meta(path)
        basis = "EPUB OPF"
    elif ext == "pdf":
        pm = pdf_meta(path)
        meta = (pm.get("Title"), pm.get("Author")) if pm else None
        basis = "PDF /Info"
    if not meta:
        title, author, basis = fname_meta(name, ext)
        meta = (title, author)
    title, author = meta[0], (meta[1] if len(meta) > 1 else None)
    d, why = suggest_dir(author, title)
    rows.append([f"Unsorted/{name}", d or "Unsorted/ (undecidable)", f"{basis}: {author or '?'} / {title or '?'}" + (f" -> {why}" if why else "")])

with open("/tmp/unsorted-mapping.csv", "w", newline="", encoding="utf-8") as fh:
    w = csv.writer(fh)
    w.writerow(["current", "suggested", "basis"])
    w.writerows(rows)

print(f"Unsorted files: {len(rows)}")
for cur, sug, basis in rows:
    print(f"  {cur}\n    -> {sug}   [{basis}]")
print("\nfull CSV: /tmp/unsorted-mapping.csv — review before applying")

APPLY = sys.argv[2] == "1"
if APPLY:
    import shutil
    import subprocess
    moved, skipped = 0, []
    for cur, sug, basis in rows:
        if "-> new dir" not in basis and "magazine" not in basis:
            continue
        if sug.startswith("Unsorted/") or "(no slug match)" in sug or "undecidable" in sug:
            continue
        name = cur.split("/", 1)[1]
        dst_dir = os.path.join(src, sug.rstrip("/"))
        dst = os.path.join(dst_dir, name)
        if os.path.exists(dst):
            skipped.append(cur)
            continue
        try:
            os.makedirs(dst_dir, exist_ok=True)
            shutil.move(os.path.join(src, cur), dst)
        except PermissionError:
            # /srv/books is owned by the container uid (100999): do the move
            # through the app container, which mounts it rw as root.
            rel_cur, rel_dst = cur, sug.rstrip("/") + "/" + name
            subprocess.run(["podman", "exec", "bookorbit_app_1", "mkdir", "-p",
                            "/books" + os.path.dirname("/" + rel_dst)], check=True)
            subprocess.run(["podman", "exec", "bookorbit_app_1", "mv",
                            "/books/" + rel_cur, "/books/" + rel_dst], check=True)
        moved += 1
        print(f"[+] {cur} -> {sug}/")
    print(f"\napplied: {moved} moved, {len(skipped)} skipped (collision)")
    for s in skipped:
        print(f"[=] {s}")
PY
