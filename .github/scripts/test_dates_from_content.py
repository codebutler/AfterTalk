import os
import tempfile
import unittest

from dates_from_content import set_dates


class DatesFromContentTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = folder.name

    def write(self, path, text):
        path = os.path.join(self.root, path)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as file:
            file.write(text)
        return path

    def test_the_date_follows_the_content(self):
        a, b = self.write("Sources/A.swift", "let a = 1"), self.write("Sources/B.swift", "let a = 2")
        self.assertEqual(set_dates(self.root), 2)
        first = os.stat(a).st_mtime_ns
        self.assertNotEqual(first, os.stat(b).st_mtime_ns)
        self.assertEqual(first % 1_000_000_000, 0)
        self.write("Sources/A.swift", "let a = 3")
        set_dates(self.root)
        self.assertNotEqual(os.stat(a).st_mtime_ns, first)
        self.write("Sources/A.swift", "let a = 1")
        set_dates(self.root)
        self.assertEqual(os.stat(a).st_mtime_ns, first)

    def test_builds_and_links_keep_their_dates(self):
        built, source = self.write(".build-wasm/A.o", "x"), self.write("A.swift", "x")
        os.symlink("missing", os.path.join(self.root, "link"))
        before = os.stat(built).st_mtime_ns
        self.assertEqual(set_dates(self.root), 1)
        self.assertEqual(os.stat(built).st_mtime_ns, before)
        self.assertNotEqual(os.stat(source).st_mtime_ns, before)


if __name__ == "__main__":
    unittest.main()
