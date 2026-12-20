import os
import plistlib
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
from check_test_isolation import compare_marks, file_mark


class IsolationObserverTests(unittest.TestCase):
    def test_rewrite_of_identical_values_is_not_reported_as_value_change(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "fixture.plist"
            values = {"synthetic-private-key": "do-not-log-this"}
            path.write_bytes(plistlib.dumps(values))
            before = file_mark(path)
            replacement = path.with_suffix(".temporary")
            replacement.write_bytes(plistlib.dumps(values, fmt=plistlib.FMT_BINARY))
            os.replace(replacement, path)
            changed = compare_marks(before, file_mark(path))
            self.assertIn("bytes", changed)
            self.assertIn("inode", changed)
            self.assertNotIn("values", changed)
            self.assertNotIn("synthetic-private-key", str(changed))
            self.assertNotIn("do-not-log-this", str(changed))

    def test_changed_value_and_presence_are_distinct(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "fixture.plist"
            before = file_mark(path)
            path.write_bytes(plistlib.dumps({"key": 1}))
            first = file_mark(path)
            self.assertEqual(compare_marks(before, first), ["presence"])
            path.write_bytes(plistlib.dumps({"key": 2}))
            self.assertIn("values", compare_marks(first, file_mark(path)))
