import hashlib
import json
import struct
import subprocess
import sys
import tempfile
import unittest
import zipfile
import zlib
from pathlib import Path

from pull_recordings import pack
from read_diag import summarize
from read_recording import audio_packets, extract, sensor_frame, validate


class RecordingTests(unittest.TestCase):
    def test_native_audio_preserves_channels_and_rejects_truncation(self):
        samples = struct.pack("<ffff", 0.25, -0.5, 0.75, -1)
        header = json.dumps(
            {"sampleRate": 48000, "channels": 2, "frameLength": 2, "bufferByteCounts": [8, 8]}
        ).encode()
        packet = struct.pack("<I", len(header)) + header + samples
        decoded = audio_packets(packet + packet)
        self.assertEqual(len(decoded), 2)
        self.assertEqual(b"".join(decoded[0][1]), samples)
        with self.assertRaises(ValueError):
            audio_packets(packet[:-1])

    def test_zip_roundtrip_preserves_all_files(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source = root / "source"
            (source / "run").mkdir(parents=True)
            (source / "run" / "original.png").write_bytes(bytes(range(256)))
            (source / "run" / "events.jsonl").write_text('{"payload":{"name":"start"}}\n')
            pack(source, root / "data.zip")
            extract(root / "data.zip", root / "restored")
            for path in source.rglob("*"):
                if path.is_file():
                    self.assertEqual(
                        path.read_bytes(),
                        (root / "restored" / path.relative_to(source)).read_bytes(),
                    )

    def test_zip_rejects_escape_duplicate_and_symlink(self):
        for filename in ("../outside", "/absolute", "C:/absolute", "..\\outside"):
            with self.subTest(filename=filename), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                with zipfile.ZipFile(root / "bad.zip", "w") as archive:
                    info = zipfile.ZipInfo("placeholder")
                    info.filename = filename
                    archive.writestr(info, "bad")
                with self.assertRaises(ValueError):
                    extract(root / "bad.zip", root / "out")

    def test_sensor_packet_keeps_nan_and_all_points(self):
        depth = struct.pack("<II", 0x7FC00001, 0x3F800000)
        point = struct.pack("<Qfff", 2**63 + 1, 1.25, -2.5, 3)
        header = {
            "kind": "sensor_frame",
            "schemaVersion": 1,
            "featureCount": 1,
            "sections": [
                {"name": "depth", "offset": 0, "bytes": 8, "width": 2, "height": 1},
                {"name": "feature_points", "offset": 8, "bytes": 20, "width": 1, "height": 1},
            ],
        }
        encoded = json.dumps(header).encode()
        raw = struct.pack("<I", len(encoded)) + encoded + depth + point
        _, payload = sensor_frame(raw)
        self.assertEqual(bytes(payload), depth + point)
        with self.assertRaises(ValueError):
            sensor_frame(raw[:-1])
        with self.assertRaises(ValueError):
            sensor_frame(raw + b"x")

    def test_validation_detects_corruption_and_unfinished_recording(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            run = root / "run"
            run.mkdir()
            metadata = {
                "schemaVersion": 3,
                "format": "prts-recording",
                "finalized": True,
                "status": {},
                "recordCounts": {"events": 1},
                "lastSequence": 1,
            }
            (run / "manifest.json").write_text(json.dumps(metadata))
            raw = b"original unchanged"
            compressor = zlib.compressobj(wbits=-15)
            compressed = compressor.compress(raw) + compressor.flush()
            (run / "data-00000.bin").write_bytes(
                struct.pack("<II", len(compressed), len(raw)) + compressed
            )
            reference = {
                "file": "data-00000.bin",
                "offset": 0,
                "codec": "deflate-raw",
                "compressedBytes": len(compressed),
                "uncompressedBytes": len(raw),
                "sha256": hashlib.sha256(raw).hexdigest(),
            }
            event = {"sequence": 1, "payload": {"kind": "original"}, "attachment": reference}
            (run / "events.jsonl").write_text(json.dumps(event) + "\n")
            self.assertEqual(validate(root)["issues"], [])
            reference["sha256"] = "bad"
            (run / "events.jsonl").write_text(json.dumps(event) + "\n")
            self.assertTrue(validate(root)["issues"])
            metadata["finalized"] = False
            (run / "manifest.json").write_text(json.dumps(metadata))
            report = validate(root)
            self.assertEqual(len(report["issues"]), 1)
            self.assertIn("checksum", report["issues"][0]["error"])
            self.assertEqual(len(report["warnings"]), 1)
            del reference["sha256"]
            metadata["lastSequence"] = 5
            metadata["recordCounts"] = {"video": 2}
            (run / "manifest.json").write_text(json.dumps(metadata))
            (run / "events.jsonl").write_text(json.dumps(event) + "\n")
            self.assertEqual(validate(root)["issues"], [])
            broken = root / "broken"
            broken.mkdir()
            (broken / "manifest.json").write_text("{")
            report = validate(root)
            self.assertEqual(len(report["issues"]), 1)
            self.assertEqual(report["runs"], [{"run": "run", "records": 1, "videos": 0}])

    def test_validation_rejects_missing_stream_and_complete_line_deletion(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            metadata = {
                "schemaVersion": 3,
                "format": "prts-recording",
                "finalized": True,
                "status": {},
                "recordCounts": {"events": 2},
                "lastSequence": 2,
            }
            (root / "manifest.json").write_text(json.dumps(metadata), encoding="utf-8")
            self.assertTrue(validate(root)["issues"])
            row = {"sequence": 1, "payload": {"name": "start"}}
            (root / "events.jsonl").write_text(json.dumps(row) + "\n", encoding="utf-8")
            self.assertTrue(validate(root)["issues"])
            # Equal counts do not hide a duplicate ID or a missing sequence.
            (root / "events.jsonl").write_text((json.dumps(row) + "\n") * 2, encoding="utf-8")
            self.assertTrue(validate(root)["issues"])
            second = {"sequence": 2, "payload": {"name": "end"}}
            (root / "events.jsonl").write_text(
                json.dumps(row) + "\n" + json.dumps(second) + "\n", encoding="utf-8"
            )
            self.assertEqual(validate(root)["issues"], [])

    def test_swapped_sensor_attachments_fail_even_with_valid_sizes_and_counts(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            manifest = {
                "schemaVersion": 3,
                "format": "prts-recording",
                "finalized": True,
                "recordCounts": {"capture": 2},
                "lastSequence": 2,
            }
            (root / "manifest.json").write_text(json.dumps(manifest))
            rows = []
            with (root / "data-00000.bin").open("wb") as binary:
                for frame_id in (1, 2):
                    frame = dict(epoch=1, frameID=frame_id, timestamp=frame_id / 10)
                    header = dict(**frame, kind="sensor_frame", schemaVersion=1, sections=[])
                    data = json.dumps(header).encode()
                    raw = struct.pack("<I", len(data)) + data
                    ref = dict(
                        file="data-00000.bin",
                        codec="raw",
                        offset=binary.tell(),
                        compressedBytes=len(raw),
                        uncompressedBytes=len(raw),
                    )
                    binary.write(struct.pack("<II", len(raw), len(raw)) + raw)
                    rows.append(dict(sequence=frame_id, payload=frame, attachment=ref))

            def save():
                (root / "capture.jsonl").write_text("".join(json.dumps(r) + "\n" for r in rows))

            save()
            self.assertEqual(validate(root)["issues"], [])
            self.assertEqual(summarize(root, verify=True)["attachmentVerified"], 2)
            for field, value in (("epoch", 2), ("frameID", True), ("timestamp", 0.11)):
                with self.subTest(field=field, value=value):
                    frame = rows[0]["payload"]
                    original, frame[field] = frame[field], value
                    save()
                    self.assertIn(field, validate(root)["issues"][0]["error"])
                    self.assertIn(
                        field, summarize(root, verify=True)["attachmentErrors"][0]["error"]
                    )
                    frame[field] = original
            rows[0]["attachment"], rows[1]["attachment"] = (
                rows[1]["attachment"],
                rows[0]["attachment"],
            )
            save()
            self.assertEqual(len(validate(root)["issues"]), 2)
            self.assertEqual(len(summarize(root, verify=True)["attachmentErrors"]), 2)

    def test_capture_requires_attachment_even_when_counts_match(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            manifest = {
                "schemaVersion": 3,
                "format": "prts-recording",
                "finalized": True,
                "recordCounts": {"capture": 1},
                "lastSequence": 1,
            }
            (root / "manifest.json").write_text(json.dumps(manifest))
            (root / "capture.jsonl").write_text('{"sequence":1,"payload":{"frameID":1}}\n')
            self.assertEqual(
                validate(root)["issues"][0]["error"], "Missing sensor frame attachment"
            )

    def test_segment_drops_take_precedence_over_launch_totals(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            manifest = {
                "schemaVersion": 3,
                "format": "prts-recording",
                "finalized": True,
                "recordCounts": {},
                "lastSequence": 0,
                "status": {"dropped": {"video": 1}},
            }
            for drops, reports_loss in [(None, True), ({"video": 1}, True), ({}, False)]:
                if drops is not None:
                    manifest["segmentDropped"] = drops
                (root / "manifest.json").write_text(json.dumps(manifest))
                report = validate(root)
                self.assertEqual(report["issues"], [])
                self.assertEqual(bool(report["warnings"]), reports_loss)
                if reports_loss:
                    self.assertEqual(report["warnings"][0]["counts"], {"video": 1})

    def test_cli_warns_for_failures_but_exits_one_for_corruption(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            command = [
                sys.executable,
                str(Path(__file__).with_name("read_recording.py")),
                temporary,
            ]
            for status, fields in [
                ({"failed": {"events": 1}}, {}),
                ({}, {"segmentFailed": {"events": 2}}),
                ({"error": "flush failed"}, {}),
            ]:
                manifest = {
                    "format": "prts-recording",
                    "schemaVersion": 3,
                    "status": status,
                    **fields,
                }
                (root / "manifest.json").write_text(json.dumps(manifest))
                result = subprocess.run(command, check=True, capture_output=True)
                report = json.loads(result.stdout)
                self.assertEqual(report["issues"], [])
                self.assertEqual(len(report["warnings"]), 2)
            (root / "manifest.json").write_text("[]")
            result = subprocess.run(command, capture_output=True)
            self.assertEqual(result.returncode, 1)
            self.assertTrue(json.loads(result.stdout)["issues"])

    def test_legacy_manifest_never_claims_complete_validation(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "manifest.json").write_text(
                json.dumps(
                    {
                        "schemaVersion": 2,
                        "format": "prts-recording",
                        "finalized": True,
                        "status": {"written": {"capture": 60}},
                    }
                ),
                encoding="utf-8",
            )
            report = validate(root)
            self.assertTrue(report["warnings"])
            self.assertEqual(report["issues"], [])

    def test_native_builds_only(self):
        root = Path(__file__).resolve().parents[1]
        project = (root / "PRTS.xcodeproj/project.pbxproj").read_text(encoding="utf-8")
        self.assertNotIn("name = Debug;", project)
        self.assertNotIn("PRTS_DEV_CAPTURE", project)
        self.assertIn("PRTS_DEV", project)
        source = (root / "PRTS/Shared/Recording/RecordingStore.swift").read_text(encoding="utf-8")
        self.assertIn("enabled && Self.compiledIn", source)


if __name__ == "__main__":
    unittest.main()
