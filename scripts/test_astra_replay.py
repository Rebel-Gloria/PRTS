import hashlib
import subprocess
import sys
import tempfile
import unittest
import zlib
from pathlib import Path


class DevCaptureTests(unittest.TestCase):
    def test_replay_preparation_imports_without_building(self):
        astra = Path(__file__).resolve().parents[1] / "Experiments" / "astra"
        for script in ("prepare.py", "prepare_product.py"):
            with self.subTest(script=script):
                result = subprocess.run(
                    [sys.executable, "-B", str(astra / script), "--help"],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_legacy_attachment_requires_one_intact_stream_and_checksum(self):
        from read_attachments import legacy_capture

        with tempfile.TemporaryDirectory() as temporary:
            folder = Path(temporary)
            raw = b'{"source":"synthetic"}'
            compressor = zlib.compressobj(wbits=-15)
            encoded = compressor.compress(raw) + compressor.flush()
            path = folder / "1-2.evidence.json.deflate"
            path.write_bytes(encoded)
            ref = {
                "file": path.name,
                "codec": "deflate-raw",
                "compressedBytes": len(encoded),
                "uncompressedBytes": len(raw),
                "sha256": hashlib.sha256(raw).hexdigest(),
            }
            self.assertEqual(legacy_capture(folder, ref), raw)
            with self.assertRaisesRegex(ValueError, "checksum"):
                legacy_capture(folder, {k: v for k, v in ref.items() if k != "sha256"})
            (folder / "link").symlink_to(path)
            for change in (
                {"file": "link"},
                {"file": "../" + path.name},
                {"codec": "raw"},
                {"compressedBytes": len(encoded) - 1},
                {"uncompressedBytes": 1},
                {"compressedBytes": True},
                {"uncompressedBytes": 64 * 1024 * 1024 + 1},
                {"sha256": "bad"},
                {"sha256": None},
            ):
                with self.subTest(change=change), self.assertRaises(ValueError):
                    legacy_capture(folder, {**ref, **change})
            for data in (encoded[:-1], encoded + b"x", b"\xff"):
                path.write_bytes(data)
                with self.subTest(size=len(data)), self.assertRaises(ValueError):
                    legacy_capture(folder, {**ref, "compressedBytes": len(data)})
