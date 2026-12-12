"""Use synthetic files without requiring a device or a recording reader."""

import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

from pull_recordings import pack


class RecordingExportTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        self.source = root / "recordings"
        self.source.mkdir()
        self.sample = self.source / "a.bin"
        self.sample.write_bytes(b"synthetic")
        self.output = root / "export.zip"

    def test_symlink_after_first_entry_leaves_no_partial_zip_and_can_retry(self):
        link = self.source / "z-link"
        link.symlink_to(self.sample)
        with self.assertRaises(ValueError):
            pack(self.source, self.output)
        self.assertFalse(self.output.exists())
        link.unlink()
        pack(self.source, self.output)
        with zipfile.ZipFile(self.output) as archive:
            self.assertEqual(archive.namelist(), ["a.bin"])
            self.assertEqual(archive.read("a.bin"), self.sample.read_bytes())

    def test_failed_write_preserves_source_and_leaves_no_zip(self):
        with patch.object(zipfile.ZipFile, "write", side_effect=OSError("write failed")):
            with self.assertRaisesRegex(OSError, "write failed"):
                pack(self.source, self.output)
        self.assertFalse(self.output.exists())
        self.assertEqual(self.sample.read_bytes(), b"synthetic")

    def test_existing_output_is_never_replaced_or_deleted(self):
        self.output.write_bytes(b"existing")
        with self.assertRaises(FileExistsError):
            pack(self.source, self.output)
        self.assertEqual(self.output.read_bytes(), b"existing")

    def test_missing_directory_does_not_produce_empty_archive(self):
        with self.assertRaises(NotADirectoryError):
            pack(self.source / "missing", self.output)
        self.assertFalse(self.output.exists())
