"""End-to-end tests for suggest-unsorted-moves.sh against a synthetic tree.

Complements test_bookmeta.py (unit-level parsing): these run the real script
in both modes against a temp SRC_DIR, covering tree matching (merge vs new
dir), magazine routing, zip slug match, collision skipping — including the
--apply move path, which is safe here because it only moves files inside the
temp tree (the podman-exec fallback triggers on PermissionError only).
"""

import csv
import os
import shutil
import subprocess
import tempfile
import unittest

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                      "..", "tools", "suggest-unsorted-moves.sh")
CSV = "/tmp/unsorted-mapping.csv"


def make_pdf(title, author):
    blob = (b"%PDF-1.4\n<< /Title (" + title.encode() + b")"
            b" /Author (" + author.encode() + b") >>\n")
    return blob


class TestSuggestMoves(unittest.TestCase):
    def setUp(self):
        self.src = tempfile.mkdtemp(prefix="books-test-")
        u = os.path.join(self.src, "Unsorted")
        os.makedirs(u)
        # new-dir rows
        with open(os.path.join(u, "somebook.pdf"), "wb") as f:
            f.write(make_pdf("Some Title", "Jane Doe"))
        with open(os.path.join(u, "[Asimov_Isaac]_Foundation(BookZZ.org).pdf"),
                  "wb") as f:
            f.write(b"%PDF-1.4\n")
        # magazine routing
        with open(os.path.join(u, "gamestar42.pdf"), "wb") as f:
            f.write(b"%PDF-1.4\n")
        # merge into an existing tree dir
        os.makedirs(os.path.join(self.src, "Existing Author", "Existing Title"))
        with open(os.path.join(u, "existing.pdf"), "wb") as f:
            f.write(make_pdf("Existing Title", "Existing Author"))
        # collision: target dir + same filename already exist
        os.makedirs(os.path.join(self.src, "Collide Author", "Collide Title"))
        with open(os.path.join(self.src, "Collide Author", "Collide Title",
                               "collide.pdf"), "wb") as f:
            f.write(b"original")
        with open(os.path.join(u, "collide.pdf"), "wb") as f:
            f.write(make_pdf("Collide Title", "Collide Author"))
        # title-only row (never auto-moved)
        with open(os.path.join(u, "random.txt"), "w") as f:
            f.write("hi")
        # zip slug match (never auto-moved; row points at the matched dir)
        with open(os.path.join(self.src, "MyZip File.txt"), "w") as f:
            f.write("x")
        with open(os.path.join(u, "myzip.zip"), "wb") as f:
            f.write(b"PK\x05\x06" + b"\x00" * 18)

    def tearDown(self):
        shutil.rmtree(self.src, ignore_errors=True)
        if os.path.exists(CSV):
            os.unlink(CSV)

    def run_script(self, *args):
        r = subprocess.run([SCRIPT, *args, self.src],
                           capture_output=True, text=True, timeout=60)
        self.assertEqual(r.returncode, 0, r.stderr)
        with open(CSV, newline="", encoding="utf-8") as f:
            return {row["current"]: row for row in csv.DictReader(f)}

    def test_dry_run_changes_nothing(self):
        rows = self.run_script()
        self.assertEqual(len(rows), 7)
        self.assertEqual(rows["Unsorted/somebook.pdf"]["suggested"],
                         "Jane Doe/Some Title")
        self.assertIn("merge into existing dir",
                      rows["Unsorted/existing.pdf"]["basis"])
        self.assertEqual(rows["Unsorted/gamestar42.pdf"]["suggested"],
                         "Magazines/GameStar/")
        self.assertEqual(rows["Unsorted/myzip.zip"]["suggested"], ".")
        # nothing moved
        self.assertTrue(os.path.isfile(
            os.path.join(self.src, "Unsorted", "somebook.pdf")))

    def test_apply_moves_confident_rows_only(self):
        self.run_script("--apply")
        u = os.path.join(self.src, "Unsorted")
        # new-dir rows moved
        self.assertTrue(os.path.isfile(
            os.path.join(self.src, "Jane Doe", "Some Title", "somebook.pdf")))
        self.assertTrue(os.path.isfile(
            os.path.join(self.src, "Asimov, Isaac", "Foundation",
                         "[Asimov_Isaac]_Foundation(BookZZ.org).pdf")))
        # magazine row moved
        self.assertTrue(os.path.isfile(
            os.path.join(self.src, "Magazines", "GameStar", "gamestar42.pdf")))
        # merge rows are suggestions only — file stays in Unsorted
        self.assertTrue(os.path.isfile(os.path.join(u, "existing.pdf")))
        # collision skipped, original untouched
        self.assertTrue(os.path.isfile(os.path.join(u, "collide.pdf")))
        with open(os.path.join(self.src, "Collide Author", "Collide Title",
                               "collide.pdf"), "rb") as f:
            self.assertEqual(f.read(), b"original")
        # title-only + zip rows never moved
        self.assertTrue(os.path.isfile(os.path.join(u, "random.txt")))
        self.assertTrue(os.path.isfile(os.path.join(u, "myzip.zip")))


if __name__ == "__main__":
    unittest.main()