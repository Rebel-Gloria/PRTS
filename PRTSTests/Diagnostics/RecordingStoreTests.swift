import Foundation
import SpatialCore
import Testing

@testable import PRTS

#if PRTS_DEV
import AVFoundation
#endif

@Suite(.serialized)
struct RecordingStoreTests {
    private func flush(_ store: RecordingStore) async {
        await withCheckedContinuation { done in store.flush { done.resume() } }
    }

    @Test func disabledStoreNeverCreatesFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = RecordingStore(root: root, enabled: false)
        store.event("test")
        store.attachment(data: Data([1, 2, 3]), kind: "original", fileExtension: "bin")
        await flush(store)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test func buildPolicyCannotBeEnabledInRelease() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RecordingStore(root: root, enabled: true)
        store.event("test")
        await flush(store)
        #if PRTS_DEV
        #expect(store.isEnabled)
        #expect(FileManager.default.fileExists(atPath: root.path))
        #else
        #expect(!store.isEnabled)
        #expect(!FileManager.default.fileExists(atPath: root.path))
        #endif
    }

    @Test func nextLaunchRemovesOnlyTemporaryExports() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let exports = base.appendingPathComponent("RecordingExports")
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        let original = base.appendingPathComponent("original.bin")
        try Data([1, 2]).write(to: original)
        try Data([3, 4]).write(to: exports.appendingPathComponent("previous.zip"))
        try RecordingArchive.removePreviousExports(at: exports)
        #expect(!FileManager.default.fileExists(atPath: exports.path))
        #expect(try Data(contentsOf: original) == Data([1, 2]))
        try RecordingArchive.removePreviousExports(at: exports)
    }

    #if PRTS_DEV
    @Test func clearAttemptsRemainingDirectoriesAfterAnError() throws {
        let files = FileManager.default
        let base = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: base) }
        let parent = base.appendingPathComponent("locked")
        let exports = parent.appendingPathComponent("RecordingExports")
        let recordings = base.appendingPathComponent("Recordings")
        try files.createDirectory(at: exports, withIntermediateDirectories: true)
        try files.createDirectory(at: recordings, withIntermediateDirectories: true)
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: parent.path)
        defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path) }
        #expect(throws: (any Error).self) {
            try RecordingStore.removeRecordingDirectories([exports, recordings])
        }
        #expect(files.fileExists(atPath: exports.path))
        #expect(!files.fileExists(atPath: recordings.path))
    }

    @MainActor
    @Test func storedArchivePreservesNestedFileAndShareDismissalDeletesOnlyZIP() throws {
        let files = FileManager.default
        let run = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let nested = run.appendingPathComponent("nested")
        try files.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: run) }
        let source = nested.appendingPathComponent("原图.jpg")
        let original = Data((0..<150_000).map { UInt8(truncatingIfNeeded: $0) })
        try original.write(to: source)
        let url = try RecordingArchive.create(from: [run])
        defer { try? files.removeItem(at: url) }
        let archive = try Data(contentsOf: url)
        func integer<T: FixedWidthInteger>(_ offset: Int, _: T.Type) -> T {
            archive.withUnsafeBytes {
                T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self))
            }
        }
        let end = archive.count - 22
        #expect(integer(end, UInt32.self) == 0x06054b50)
        #expect(integer(end + 10, UInt16.self) == 1)
        let central = Int(integer(end + 16, UInt32.self))
        #expect(integer(central, UInt32.self) == 0x02014b50)
        #expect(integer(central + 10, UInt16.self) == 0)
        #expect(integer(central + 16, UInt32.self) == 0xd47035)
        #expect(integer(central + 24, UInt32.self) == original.count)
        let nameSize = Int(integer(central + 28, UInt16.self))
        let name = String(
            decoding: archive[(central + 46)..<(central + 46 + nameSize)],
            as: UTF8.self
        )
        #expect(name == run.lastPathComponent + "/nested/原图.jpg")
        let local = Int(integer(central + 42, UInt32.self))
        #expect(integer(local, UInt32.self) == 0x04034b50)
        #expect(integer(local + 14, UInt32.self) == 0xd47035)
        let content = local + 30 + nameSize + Int(integer(local + 28, UInt16.self))
        #expect(archive[content..<central] == original)

        let model = ProbeViewModel(engine: ProbeEngine(), feedback: PathHaptics())
        model.exportURL = url
        model.finishSharing(url)
        model.finishSharing(url)
        #expect(model.exportURL == nil)
        #expect(!files.fileExists(atPath: url.path))
        #expect(try Data(contentsOf: source) == original)
    }

    @Test func looseFilesCannotCreateAnEmptyExport() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: root)
        defer { try? files.removeItem(at: root) }
        let store = RecordingStore(root: root)
        await flush(store)
        try files.removeItem(at: root)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        try Data([1]).write(to: root.appendingPathComponent("stray"))
        let result: Result<URL, Error> = await withCheckedContinuation { done in
            store.export { done.resume(returning: $0) }
        }
        if case .failure(RecordingError.noData) = result { return }
        Issue.record("A loose file must produce the no-data result")
    }

    private actor StopBarrier {
        private var entered = false
        private var arrival: CheckedContinuation<Void, Never>?
        private var release: CheckedContinuation<Void, Never>?
        func stop() async {
            await withCheckedContinuation { done in
                entered = true
                release = done
                arrival?.resume()
                arrival = nil
            }
        }
        func waitForStop() async {
            if entered { return }
            await withCheckedContinuation { arrival = $0 }
        }
        func finish() {
            release?.resume()
            release = nil
        }
    }

    @Test func clearBlocksProducersUntilShutdownFinishes() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let store = RecordingStore(root: base.appendingPathComponent("Recordings"))
        store.event("before_reset")
        await flush(store)
        let previous = store.status().runID
        let barrier = StopBarrier()
        let reset = Task {
            await withCheckedContinuation { done in
                store.clear(afterStopping: { await barrier.stop() }) {
                    done.resume(returning: $0)
                }
            }
        }
        await barrier.waitForStop()
        store.event("late_spatial_result")
        await flush(store)
        #expect(
            FileManager.default.fileExists(atPath: store.root.appendingPathComponent(previous).path)
        )
        await barrier.finish()
        try await reset.value.get()
        store.event("new_runtime")
        await flush(store)
        let directory = store.root.appendingPathComponent(store.status().runID)
        let events = try String(
            contentsOf: directory.appendingPathComponent("events.jsonl"),
            encoding: .utf8
        )
        #expect(!events.contains("before_reset"))
        #expect(!events.contains("late_spatial_result"))
        #expect(events.contains("new_runtime"))
    }

    @Test func exportSealsOneSnapshotAndKeepsRecording() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RecordingStore(root: root)
        store.noteGap("video")
        store.event("before_export")
        await flush(store)
        let firstID = store.status().runID
        let result: Result<URL, Error> = await withCheckedContinuation { done in
            store.export { done.resume(returning: $0) }
        }
        let archive = try result.get()
        defer { try? FileManager.default.removeItem(at: archive) }
        #expect(try Data(contentsOf: archive).prefix(2) == Data([0x50, 0x4b]))
        store.event("after_export")
        await flush(store)
        #expect(store.status().runID != firstID)
        let data = try Data(
            contentsOf: root.appendingPathComponent(firstID).appendingPathComponent("manifest.json")
        )
        let manifest = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(manifest["finalized"] as? Bool == true)
        #expect(manifest["complete"] as? Bool == false)
        #expect(manifest["segmentDropped"] as? [String: Int] == ["video": 1])
        let status = try #require(manifest["status"] as? [String: Any])
        #expect(status["runID"] as? String == firstID)
        #expect(manifest["recordCounts"] as? [String: Int] == ["events": 3])
        #expect(manifest["lastSequence"] as? Int == 3)
        await withCheckedContinuation { done in store.suspend { done.resume() } }
        let secondData = try Data(
            contentsOf: root.appendingPathComponent(store.status().runID).appendingPathComponent(
                "manifest.json"
            )
        )
        let second = try #require(JSONSerialization.jsonObject(with: secondData) as? [String: Any])
        #expect(second["recordCounts"] as? [String: Int] == ["events": 2])
        #expect(second["lastSequence"] as? Int == 2)
        #expect(second["complete"] as? Bool == true)
        #expect(second["segmentDropped"] as? [String: Int] == [:])
        #expect(store.status().dropped["video"] == 1)
    }

    @Test func clearRejectsLateOriginalsAndAutomaticallyResumes() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = base.appendingPathComponent("Recordings")
        defer { try? FileManager.default.removeItem(at: base) }
        let store = RecordingStore(root: root)
        let oldGeneration = store.admissionGeneration
        store.event("before_clear")
        await flush(store)
        let clearResult: Result<Void, Error> = await withCheckedContinuation { done in
            store.clear { done.resume(returning: $0) }
        }
        try clearResult.get()
        // Sample on the disk queue so a stale reservation cannot drain before the check.
        let (before, after) = await withCheckedContinuation { done in
            store.flush {
                let before = store.status()
                store.attachment(
                    data: Data([4, 5]),
                    kind: "late_original",
                    fileExtension: "bin",
                    generation: oldGeneration
                )
                store.submit(
                    .analysis,
                    estimatedBytes: 64 * 1024 * 1024 + 1,
                    generation: oldGeneration
                ) {
                    throw RecordingError.writeFailed
                }
                done.resume(returning: (before, store.status()))
            }
        }
        #expect(after.attempted == before.attempted)
        #expect(after.dropped == before.dropped)
        #expect(after.pending == before.pending)
        #expect(after.pendingBytes == before.pendingBytes)
        store.event("after_clear", generation: store.admissionGeneration)
        await flush(store)
        let directories = try FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil
        )
        #expect(directories.count == 1)
        let events = try String(
            contentsOf: #require(directories.first).appendingPathComponent("events.jsonl"),
            encoding: .utf8
        )
        #expect(events.contains("clear_completed"))
        #expect(events.contains("after_clear"))
        #expect(!events.contains("before_clear"))
        #expect(!events.contains("late_original"))
    }

    @Test func attachmentPreservesEveryByteAndReportsWriteFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RecordingStore(root: root)
        let raw = Data((0..<4096).map { UInt8($0 % 256) })
        store.attachment(data: raw, kind: "synthetic", fileExtension: "bin")
        await flush(store)
        let directory = try #require(
            FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first
        )
        let lines = try String(
            contentsOf: directory.appendingPathComponent("events.jsonl"),
            encoding: .utf8
        )
        .split(separator: "\n")
        let objects = try lines.map {
            try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
        let references = objects.compactMap { $0?["attachment"] as? [String: Any] }
        let reference = try #require(references.first)
        let file = try #require(reference["file"] as? String)
        let data = try Data(contentsOf: directory.appendingPathComponent(file))
        let decoded = try (data.dropFirst(8) as NSData).decompressed(using: .zlib) as Data
        #expect(decoded == raw)
        store.submit(.events) { throw RecordingError.writeFailed }
        await flush(store)
        #expect(store.status().error != nil)
        #expect(store.status().failed["events"] == 1)
    }

    @Test func failedJSONLWriteRollsBackOnlyItsAttachment() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let store = RecordingStore(root: root)
        store.attachment(data: Data([1, 2, 3]), kind: "first", fileExtension: "jpg")
        await flush(store)
        let before = store.status()
        let run = root.appendingPathComponent(before.runID)
        let binary = run.appendingPathComponent("data-00000.bin")
        let first = try Data(contentsOf: binary)
        #expect(first == Data([3, 0, 0, 0, 3, 0, 0, 0, 1, 2, 3]))

        let index = run.appendingPathComponent("analysis.jsonl")
        try files.createDirectory(at: index, withIntermediateDirectories: false)
        store.submit(.analysis) {
            .init(json: Data("{}".utf8), binary: Data([4, 5, 6]), alreadyCompressed: true)
        }
        await flush(store)
        let afterFailure = store.status()
        #expect(afterFailure.failed["analysis"] == 1)
        #expect(afterFailure.written == before.written)
        #expect(afterFailure.bytesWritten == before.bytesWritten)
        #expect(try Data(contentsOf: binary) == first)

        try files.removeItem(at: index)
        store.submit(.analysis) {
            .init(json: Data("{}".utf8), binary: Data([7, 8]), alreadyCompressed: true)
        }
        await flush(store)
        let line = try Data(contentsOf: index)
        let row = try #require(JSONSerialization.jsonObject(with: line) as? [String: Any])
        let ref = try #require(row["attachment"] as? [String: Any])
        #expect(row["sequence"] as? Int == 3)
        #expect(ref["file"] as? String == binary.lastPathComponent)
        #expect(ref["offset"] as? Int == first.count)
        let last = Data([2, 0, 0, 0, 2, 0, 0, 0, 7, 8])
        #expect(try Data(contentsOf: binary) == first + last)
        #expect(store.status().bytesWritten == before.bytesWritten + line.count + last.count)
    }

    @Test func rawAttachmentAndLifecycleSurviveAWriteFailure() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let store = RecordingStore(root: root)
        await flush(store)
        let run = root.appendingPathComponent(store.status().runID)
        let blocked = run.appendingPathComponent("analysis.jsonl")
        try files.createDirectory(at: blocked, withIntermediateDirectories: false)
        store.submit(.analysis) { .init(json: Data("{}".utf8)) }
        await flush(store)
        #expect(store.status().failed["analysis"] == 1)
        try files.removeItem(at: blocked)
        store.submit(.analysis) { .init(json: Data("{}".utf8)) }
        let original = Data([0xff, 0xd8, 0xff, 0xd9])
        store.attachment(data: original, kind: "original", fileExtension: "JPEG")
        store.flushSynchronously(lifecycle: "will_terminate")
        let events = try String(
            contentsOf: run.appendingPathComponent("events.jsonl"),
            encoding: .utf8
        )
        let rows = try events.split(separator: "\n").map {
            try #require(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
        let ref = try #require(rows.compactMap { $0["attachment"] as? [String: Any] }.first)
        #expect(ref["codec"] as? String == "raw")
        #expect(ref["sha256"] == nil)
        let file = try #require(ref["file"] as? String)
        let bin = try Data(contentsOf: run.appendingPathComponent(file))
        #expect(bin == Data([4, 0, 0, 0, 4, 0, 0, 0]) + original)
        #expect(events.contains("will_terminate"))
        #expect(store.status().written["analysis"] == 1)

        func manifest(_ directory: URL) throws -> [String: Any] {
            let data = try Data(contentsOf: directory.appendingPathComponent("manifest.json"))
            return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        await withCheckedContinuation { done in store.suspend { done.resume() } }
        let sealed = try manifest(run)
        #expect(sealed["segmentFailed"] as? [String: Int] == ["analysis": 1])
        #expect(sealed["lastSequence"] as? Int == 5)
        store.event("next")
        await withCheckedContinuation { done in store.suspend { done.resume() } }
        let next = try manifest(root.appendingPathComponent(store.status().runID))
        #expect(next["segmentFailed"] as? [String: Int] == [:])
        #expect(next["complete"] as? Bool == true)
    }

    @Test func videoKeepsNativeDimensionsAndSourceTimestamps() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var pixelBuffer: CVPixelBuffer?
        #expect(
            CVPixelBufferCreate(
                nil,
                128,
                96,
                kCVPixelFormatType_32BGRA,
                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
                &pixelBuffer
            ) == kCVReturnSuccess
        )
        let image = try #require(pixelBuffer)
        CVPixelBufferLockBaseAddress(image, [])
        memset(CVPixelBufferGetBaseAddress(image), 80, CVPixelBufferGetDataSize(image))
        CVPixelBufferUnlockBaseAddress(image, [])
        let store = RecordingStore(root: root)
        store.videoFrame(pixelBuffer: image, timestamp: 42, metadata: ["source": "synthetic"])
        await flush(store)
        await withCheckedContinuation { done in store.suspend { done.resume() } }
        let directory = try #require(
            FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first
        )
        let line = try String(
            contentsOf: directory.appendingPathComponent("video.jsonl"),
            encoding: .utf8
        )
        let record = try #require(
            JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        )
        let payload = try #require(record["payload"] as? [String: Any])
        #expect(payload["timestamp"] as? Double == 42)
        #expect(payload["pts"] as? Double == 0)
        let asset = AVURLAsset(
            url: directory.appendingPathComponent(try #require(payload["file"] as? String))
        )
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let size = try await track.load(.naturalSize)
        #expect(size.width == 128 && size.height == 96)
        #expect(store.status().error == nil)
    }
    #endif
}
