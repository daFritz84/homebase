"""Pure metadata-parsing helpers for the bookorbit library tools.

Extracted verbatim from suggest-unsorted-moves.sh so the PDF /Info +
filename heuristics can be fixture-tested (bookorbit/tests/test_bookmeta.py)
without touching /srv/books. Keep this file stdlib-only and side-effect-free;
the caller owns all I/O.
"""

import os
import re
import zipfile
import xml.etree.ElementTree as ET

BAD = re.compile(r"[/\x00-\x1f]")


def clean(p):
    return re.sub(r"\s+", " ", BAD.sub("-", p)).strip().rstrip(".")


def norm(s):
    return re.sub(r"[^a-z0-9]+", " ", s.lower()).strip()


def slug(s):
    """Zip slug-match normalization: alphanumerics only (the two sides of a
    match are normalized identically — regression: unnormalized slugs missed
    punctuation differences)."""
    return re.sub(r"[^a-z0-9]", "", s.lower())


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