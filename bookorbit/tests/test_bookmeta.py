"""Fixture tests for bookorbit/tools/bookmeta.py — the PDF /Info, EPUB OPF
and filename heuristics used by suggest-unsorted-moves.sh.

Every case below maps to a regression that shipped and was patched
reactively (git log 2026-12: UTF-16 BE/LE BOM in hex strings, BOM in
plain-string values, junk /Info values, normalized zip slug match,
Last_First author form). Run: python3 -m unittest discover -s bookorbit/tests
"""

import os
import sys
import tempfile
import unittest
import zipfile

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                "..", "tools"))

from bookmeta import (author_norm, clean, epub_meta, fname_meta,  # noqa: E402
                      pdf_meta, slug)


def make_pdf(**entries):
    """Minimal PDF-ish blob with /Key (literal) or /Key <hex> info entries."""
    blob = b"%PDF-1.4\n1 0 obj\n<< /Type /Catalog >>\nendobj\n2 0 obj\n<<\n"
    for key, val in entries.items():
        blob += b"/" + key.encode() + b" " + val + b"\n"
    blob += b">>\nendobj\n"
    fd, path = tempfile.mkstemp(suffix=".pdf")
    with os.fdopen(fd, "wb") as f:
        f.write(blob)
    return path


def lit(text):
    return b"(" + text + b")"


def hx(data):
    return b"<" + data.hex().encode() + b">"


class TestPdfMeta(unittest.TestCase):
    def setUp(self):
        self.tmp = []

    def tearDown(self):
        for p in self.tmp:
            os.unlink(p)

    def pdf(self, **entries):
        p = make_pdf(**entries)
        self.tmp.append(p)
        return p

    def test_plain_literal_string(self):
        self.assertEqual(pdf_meta(self.pdf(Title=lit(b"The Starless Sea")))["Title"],
                         "The Starless Sea")

    def test_escaped_parens_truncated_and_rejected(self):
        # known limitation: the ([^)]{2,200}) capture stops at the first raw
        # ')', so an escaped '\)' truncates the value, which the backslash
        # check then rejects. Pinned as-is (do not "fix" without a real case).
        self.assertIsNone(pdf_meta(self.pdf(Title=lit(b"Foo \\(Bar\\)"))))

    def test_hex_utf16_be_bom(self):
        val = b"\xfe\xff" + "Café".encode("utf-16-be")
        self.assertEqual(pdf_meta(self.pdf(Title=hx(val)))["Title"], "Café")

    def test_hex_utf16_le_bom(self):
        # regression be2583b: UTF-16 LE BOM in hex strings
        val = b"\xff\xfe" + "Café".encode("utf-16-le")
        self.assertEqual(pdf_meta(self.pdf(Title=hx(val)))["Title"], "Café")

    def test_plain_string_utf16_be_bom(self):
        # regression c924482: BOM in plain-string (literal) /Info values
        val = b"\xfe\xff" + "Hello".encode("utf-16-be")
        self.assertEqual(pdf_meta(self.pdf(Title=lit(val)))["Title"], "Hello")

    def test_plain_string_utf16_le_bom(self):
        val = b"\xff\xfe" + "Hello".encode("utf-16-le")
        self.assertEqual(pdf_meta(self.pdf(Title=lit(val)))["Title"], "Hello")

    def test_hex_latin1_without_bom(self):
        self.assertEqual(pdf_meta(self.pdf(Title=hx("Grüße".encode("latin-1"))))["Title"],
                         "Grüße")

    def test_junk_values_rejected(self):
        # regression 1dd31ea: producer/tool junk must not become a title
        for junk in (b"Microsoft Word", b"author", b"untitled", b"page 1"):
            self.assertIsNone(pdf_meta(self.pdf(Title=lit(junk))), junk)
        self.assertIsNone(pdf_meta(self.pdf(Author=lit(b"administrator"))))

    def test_valid_author_kept(self):
        self.assertEqual(pdf_meta(self.pdf(Author=lit(b"Iain M. Banks")))["Author"],
                         "Iain M. Banks")

    def test_invalid_hex_returns_none(self):
        # odd-length hex passes the regex but bytes.fromhex raises -> None
        p = make_pdf(Title=b"<abcde>")
        self.tmp.append(p)
        self.assertIsNone(pdf_meta(p))

    def test_no_info_returns_none(self):
        self.assertIsNone(pdf_meta(self.pdf()))


class TestAuthorNorm(unittest.TestCase):
    def test_first_last_to_last_comma_first(self):
        self.assertEqual(author_norm("John Smith"), "Smith, John")

    def test_already_inverted_untouched(self):
        self.assertEqual(author_norm("Smith, John"), "Smith, John")

    def test_single_word_untouched(self):
        self.assertEqual(author_norm("Madonna"), "Madonna")

    def test_whitespace_collapsed(self):
        self.assertEqual(author_norm("  Iain   M.  Banks  "), "Banks, Iain M.")


class TestSlug(unittest.TestCase):
    def test_alnum_only_lowercase(self):
        # regression 1dd31ea: both sides normalized identically
        self.assertEqual(slug("Some_Book!(Title)"), "somebooktitle")

    def test_match_after_punctuation_difference(self):
        self.assertEqual(slug("The_Hobbit"), slug("the-hobbit"))


class TestFnameMeta(unittest.TestCase):
    # fname_meta() takes the FULL filename (it strips the extension itself).

    def test_bookzz_last_first(self):
        title, author, basis = fname_meta("[Asimov_Isaac]_Foundation(BookZZ.org).pdf", "pdf")
        self.assertEqual((title, author, basis),
                         ("Foundation", "Asimov, Isaac", "BookZZ filename"))

    def test_author_dash_title_with_libgen_suffix(self):
        title, author, basis = fname_meta("Frank Herbert - Dune - libgen.lc.pdf", "pdf")
        self.assertEqual((title, author),
                         ("Dune", "Herbert, Frank"))
        self.assertEqual(basis, "filename 'Author - Title'")

    def test_leading_date_prefix_stripped(self):
        title, author, _ = fname_meta("20191231 Frank Herbert - Dune.pdf", "pdf")
        self.assertEqual((title, author), ("Dune", "Herbert, Frank"))

    def test_dotted_slug(self):
        title, author, basis = fname_meta("some.dotted.slug.filename.pdf", "pdf")
        self.assertEqual((title, author, basis),
                         ("some dotted slug filename", None, "dotted-slug filename"))

    def test_bare_filename(self):
        title, author, basis = fname_meta("randomnotes.txt", "txt")
        self.assertEqual((title, author, basis),
                         ("randomnotes", None, "bare filename"))


class TestClean(unittest.TestCase):
    def test_slashes_and_control_chars_to_dash(self):
        self.assertEqual(clean("A/B\x1cC"), "A-B-C")

    def test_trailing_dot_stripped(self):
        self.assertEqual(clean("Some Book."), "Some Book")


class TestEpubMeta(unittest.TestCase):
    OPF = """<?xml version="1.0"?>
<package xmlns="http://www.idpf.org/2007/opf" version="2.0">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:title>Test Book</dc:title>
    <dc:creator>John Smith</dc:creator>
  </metadata>
</package>
"""

    def test_opf_title_and_creator(self):
        fd, path = tempfile.mkstemp(suffix=".epub")
        os.close(fd)
        with zipfile.ZipFile(path, "w") as z:
            z.writestr("content.opf", self.OPF)
        try:
            self.assertEqual(epub_meta(path), ("Test Book", "Smith, John"))
        finally:
            os.unlink(path)

    def test_not_a_zip_returns_none(self):
        fd, path = tempfile.mkstemp(suffix=".epub")
        os.write(fd, b"not a zip")
        os.close(fd)
        try:
            self.assertIsNone(epub_meta(path))
        finally:
            os.unlink(path)


if __name__ == "__main__":
    unittest.main()