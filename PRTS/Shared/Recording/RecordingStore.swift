import Foundation
import SpatialCore

#if PRTS_DEV
import AVFoundation

nonisolated final class RecordingTimestamp: @unchecked Sendable {
    static let shared = RecordingTimestamp()
    private let formatter = ISO8601DateFormatter()
    private let lock = NSLock()

    func string(from date: Date) -> String { lock.withLock { formatter.string(from: date) } }
}
#endif

/// One recording owner for spatial inputs, interactions and media. Release never opens this store.
nonisolated final class RecordingStore: @unchecked Sendable {
    static let shared = RecordingStore()
    static var compiledIn: Bool {
        #if PRTS_DEV
        true
        #else
        false
        #endif
    }
    let isEnabled: Bool
    let root: URL
    private let lock = NSLock()
    private var state = DiagnosticStatus()
    private var generation: UInt64 = 0
    #if PRTS_DEV
    // A busy recording queue must release each packet's temporary Foundation objects.
    private let queue = DispatchQueue(
        label: "prts.recording.disk",
        qos: .utility,
        autoreleaseFrequency: .workItem
    )
    private let exportQueue = DispatchQueue(label: "prts.recording.export", qos: .utility)
    private var capacityRetryAt: Double = 0
    private var clearing = false
    private var maintenance = false
    private var videoPending = 0
    // The following state belongs to queue. Sealed directories are immutable during export.
    private var directory: URL?
    private var handles: [String: FileHandle] = [:]
    private var sequence: UInt64 = 0
    private var droppedAtLastSeal: [String: Int] = [:]
    private var failedAtLastSeal: [String: Int] = [:]
    private var streamCounts: [String: Int] = [:]
    private var segment = 0
    private var segmentBytes = 0
    private var openedAt = Date()
    private let launchID = UUID().uuidString
    private var lastCheckpoint: Double = 0
    private var lastCapacityCheck: Double = 0
    private var video: RecordingVideoWriter?
    private var videoSource: String?
    // Accessed only on the disk queue, including writer completion callbacks.
    private final class VideoFinalizations: @unchecked Sendable {
        let group = DispatchGroup()
        var lateFailures = 0
        var lastError: String?
    }
    private var finalizations = VideoFinalizations()
    #endif

    init(root: URL? = nil, enabled: Bool = RecordingStore.compiledIn) {
        self.root =
            root
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Recordings", isDirectory: true)
        isEnabled = enabled && Self.compiledIn
        if isEnabled { event("recording_started", details: ["reason": "app_launch"]) }
    }

    func status() -> DiagnosticStatus { lock.withLock { state } }
    var admissionGeneration: UInt64 { lock.withLock { generation } }

    #if PRTS_DEV
    private func admit(
        _ kind: String,
        bytes: Int,
        generation expected: UInt64? = nil,
        videoFrame: Bool = false
    ) -> UInt64? {
        guard isEnabled else { return nil }
        return lock.withLock {
            guard expected == nil || expected == generation else { return nil }
            state.attempted[kind, default: 0] += 1
            guard !clearing, ProcessInfo.processInfo.systemUptime >= capacityRetryAt,
                state.pending < 128,
                state.pendingBytes + bytes <= 64 * 1024 * 1024,
                !videoFrame || videoPending < 3
            else {
                state.dropped[kind, default: 0] += 1
                return nil
            }
            state.pending += 1
            state.pendingBytes += bytes
            if videoFrame { videoPending += 1 }
            return generation
        }
    }

    private func complete(_ bytes: Int, videoFrame: Bool = false) {
        lock.withLock {
            state.pending -= 1
            state.pendingBytes -= bytes
            if videoFrame { videoPending -= 1 }
        }
    }

    private func valid(_ token: UInt64, kind: String) -> Bool {
        lock.withLock {
            guard token == generation, !clearing else { return false }
            if ProcessInfo.processInfo.systemUptime < capacityRetryAt {
                state.dropped[kind, default: 0] += 1
                return false
            }
            return true
        }
    }

    private func fail(_ error: Error, kind: String) {
        lock.withLock {
            state.error = error.localizedDescription
            state.failed[kind, default: 0] += 1
        }
        // Never recursively send recording failures to a logger that records to this store.
        try? checkpoint()
    }

    private static func eventPacket(
        _ name: String,
        details: [String: String],
        uptime: Double,
        date: Date
    ) throws -> DiagnosticPacket {
        nonisolated struct Event: Encodable, Sendable {
            let name: String
            let details: [String: String]
            let uptime: Double
            let wallTime: String
        }
        let value = Event(
            name: name,
            details: details,
            uptime: uptime,
            wallTime: RecordingTimestamp.shared.string(from: date)
        )
        return .init(json: try DiagnosticJSON.encode(value))
    }

    #endif

    func event(_ name: String, details: [String: String] = [:], generation: UInt64? = nil) {
        #if PRTS_DEV
        let now = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        let cost = details.reduce(name.utf8.count + 4096) {
            $0 + $1.key.utf8.count + $1.value.utf8.count
        }
        submit(.events, estimatedBytes: cost, generation: generation) {
            try Self.eventPacket(name, details: details, uptime: uptime, date: now)
        }
        #endif
    }

    func noteGap(_ kind: String, generation expected: UInt64? = nil) {
        guard isEnabled else { return }
        lock.withLock {
            guard expected == nil || expected == generation else { return }
            state.dropped[kind, default: 0] += 1
        }
    }

    func submit(
        _ stream: DiagnosticStream,
        estimatedBytes: Int = 4096,
        generation expectedGeneration: UInt64? = nil,
        make: @escaping @Sendable () throws -> DiagnosticPacket
    ) {
        #if PRTS_DEV
        let cost = max(estimatedBytes, 4096)
        guard let token = admit(stream.rawValue, bytes: cost, generation: expectedGeneration) else {
            return
        }
        let received = ProcessInfo.processInfo.systemUptime
        let wallTime = Date().timeIntervalSince1970
        queue.async { [self] in
            defer { complete(cost) }
            guard valid(token, kind: stream.rawValue) else { return }
            do {
                try prepare()
                try write(
                    try make(),
                    stream: stream.rawValue,
                    received: received,
                    wallTime: wallTime
                )
            } catch { fail(error, kind: stream.rawValue) }
        }
        #endif
    }

    /// Non-video originals and exact model payloads retain their original bytes.
    func attachment(
        data: Data,
        kind: String,
        fileExtension: String,
        metadata: [String: String] = [:],
        generation expectedGeneration: UInt64? = nil
    ) {
        #if PRTS_DEV
        nonisolated struct Header: Encodable, Sendable {
            let kind: String, fileExtension: String, metadata: [String: String]
        }
        let header = Header(kind: kind, fileExtension: fileExtension, metadata: metadata)
        submit(.events, estimatedBytes: data.count + 4096, generation: expectedGeneration) {
            let compressed: Bool
            switch fileExtension.lowercased() {
            case "jpg", "jpeg", "png", "heic", "mp4", "mov", "m4a", "aac": compressed = true
            default: compressed = false
            }
            return .init(
                json: try DiagnosticJSON.encode(header),
                binary: data,
                alreadyCompressed: compressed
            )
        }
        #endif
    }

    #if PRTS_DEV
    private final class Image: @unchecked Sendable {
        let buffer: CVPixelBuffer
        init(_ buffer: CVPixelBuffer) { self.buffer = buffer }
    }

    func videoFrame(
        pixelBuffer: CVPixelBuffer,
        timestamp: Double,
        metadata: [String: String] = [:]
    ) {
        let cost = CVPixelBufferGetDataSize(pixelBuffer) + 4096
        guard timestamp.isFinite, let token = admit("video", bytes: cost, videoFrame: true) else {
            return
        }
        let image = Image(pixelBuffer)
        queue.async { [self] in
            defer { complete(cost, videoFrame: true) }
            guard valid(token, kind: "video") else { return }
            do {
                try prepare()
                if let video,
                    timestamp - video.origin >= 30 || timestamp < video.origin
                        || video.width != CVPixelBufferGetWidth(image.buffer)
                        || video.height != CVPixelBufferGetHeight(image.buffer)
                        || videoSource != metadata["source"]
                {
                    finishVideo(video)
                    self.video = nil
                }
                if video == nil, let directory {
                    video = try RecordingVideoWriter(
                        directory: directory,
                        image: image.buffer,
                        timestamp: timestamp
                    )
                    videoSource = metadata["source"]
                }
                guard let video else { throw RecordingError.writeFailed }
                guard try video.append(image.buffer, timestamp: timestamp) else {
                    lock.withLock { state.dropped["video", default: 0] += 1 }
                    return
                }
                let value: [String: Any] = [
                    "kind": "video_frame", "file": video.file, "timestamp": timestamp,
                    "pts": timestamp - video.origin, "width": video.width, "height": video.height,
                    "metadata": metadata,
                ]
                try write(
                    .init(json: JSONSerialization.data(withJSONObject: value)),
                    stream: "video",
                    received: ProcessInfo.processInfo.systemUptime,
                    wallTime: Date().timeIntervalSince1970
                )
            } catch {
                if let video { finishVideo(video) }
                video = nil
                fail(error, kind: "video")
            }
        }
    }

    private func finishVideo(_ writer: RecordingVideoWriter) {
        let segment = finalizations
        segment.group.enter()
        writer.finish { [self] error in
            queue.async { [self] in
                defer { segment.group.leave() }
                guard let error else { return }
                if segment === finalizations {
                    fail(RecordingError.video(error), kind: "video_finalize")
                } else {
                    // The sealed snapshot predates this callback. Charge only its segment.
                    segment.lateFailures += 1
                    segment.lastError = error
                    failedAtLastSeal["video_finalize", default: 0] += 1
                    lock.withLock { state.failed["video_finalize", default: 0] += 1 }
                }
            }
        }
    }

    func endVideoSegment(source: String) {
        queue.async { [self] in
            guard videoSource == source, let video else { return }
            finishVideo(video)
            self.video = nil
            videoSource = nil
        }
        event("video_source_stopped", details: ["source": source])
    }

    private func prepare() throws {
        let files = FileManager.default
        if directory == nil {
            let id =
                RecordingTimestamp.shared.string(from: Date()).replacingOccurrences(
                    of: ":",
                    with: "-"
                )
                + "-" + UUID().uuidString
            let next = root.appendingPathComponent(id, isDirectory: true)
            try files.createDirectory(at: next, withIntermediateDirectories: true)
            var excluded = root
            var resources = URLResourceValues()
            resources.isExcludedFromBackup = true
            try excluded.setResourceValues(resources)
            directory = next
            openedAt = Date()
            sequence = 0
            streamCounts = [:]
            segment = 0
            segmentBytes = 0
            lock.withLock { state.runID = id }
            try checkpoint()
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastCapacityCheck >= 1 {
            let capacity = try root.resourceValues(forKeys: [
                .volumeAvailableCapacityForImportantUsageKey
            ])
            .volumeAvailableCapacityForImportantUsage
            lastCapacityCheck = now
            if let capacity, capacity < 256 * 1024 * 1024 {
                lock.withLock { capacityRetryAt = now + 1 }
                throw RecordingError.insufficientSpace
            }
            lock.withLock {
                if capacityRetryAt > 0 { state.error = nil }
                capacityRetryAt = 0
            }
        }
    }

    private func handle(_ name: String) throws -> FileHandle {
        if let handle = handles[name] { return handle }
        guard let directory else { throw RecordingError.noData }
        let url = directory.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: url.path),
            !FileManager.default.createFile(atPath: url.path, contents: nil)
        {
            throw RecordingError.writeFailed
        }
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        handles[name] = handle
        return handle
    }

    private func write(
        _ packet: DiagnosticPacket,
        stream: String,
        received: Double,
        wallTime: Double
    ) throws {
        let next = sequence + 1
        let written = ProcessInfo.processInfo.systemUptime
        var line = Data("{\"sequence\":\(next),\"recordedUptime\":\(received),".utf8)
        line.reserveCapacity(packet.json.count + (packet.binary == nil ? 160 : 320))
        line.append(
            contentsOf: "\"writtenUptime\":\(written),\"recordedWallTime\":\(wallTime),".utf8
        )
        var pendingAttachment: (file: FileHandle, offset: UInt64, bytes: Int)?
        defer {
            if let pendingAttachment {
                try? pendingAttachment.file.truncate(atOffset: pendingAttachment.offset)
            }
        }
        if let binary = packet.binary {
            let stored =
                packet.alreadyCompressed
                ? binary : try (binary as NSData).compressed(using: .zlib) as Data
            if segmentBytes > 0, segmentBytes + stored.count + 8 > 32 * 1024 * 1024 {
                let previous = handles.removeValue(forKey: String(format: "data-%05d.bin", segment))
                try previous?.synchronize()
                try previous?.close()
                segment += 1
                segmentBytes = 0
            }
            let name = String(format: "data-%05d.bin", segment)
            let output = try handle(name)
            let offset = try output.offset()
            var compressedLength = UInt32(stored.count).littleEndian
            var rawLength = UInt32(binary.count).littleEndian
            var header = withUnsafeBytes(of: &compressedLength) { Data($0) }
            withUnsafeBytes(of: &rawLength) { header.append(contentsOf: $0) }
            pendingAttachment = (output, offset, header.count + stored.count)
            try output.write(contentsOf: header)
            try output.write(contentsOf: stored)
            let codec = packet.alreadyCompressed ? "raw" : "deflate-raw"
            line.append(
                contentsOf: "\"attachment\":{\"file\":\"\(name)\",\"offset\":\(offset),".utf8
            )
            line.append(
                contentsOf: "\"codec\":\"\(codec)\",\"compressedBytes\":\(stored.count),".utf8
            )
            line.append(contentsOf: "\"uncompressedBytes\":\(binary.count)},".utf8)
        }
        line.append(contentsOf: "\"payload\":".utf8)
        line.append(packet.json)
        line.append(contentsOf: "}\n".utf8)
        let streamHandle = try handle(stream + ".jsonl")
        let lineStart = try streamHandle.offset()
        do {
            try streamHandle.write(contentsOf: line)
        } catch {
            // A partial line must not consume a sequence number or prefix the next record.
            try? streamHandle.truncate(atOffset: lineStart)
            throw error
        }
        // A complete JSONL line commits its attachment, even if the checkpoint fails.
        let binaryBytes = pendingAttachment?.bytes ?? 0
        pendingAttachment = nil
        segmentBytes += binaryBytes
        sequence = next
        lock.withLock {
            state.bytesWritten += line.count + binaryBytes
            state.written[stream, default: 0] += 1
        }
        streamCounts[stream, default: 0] += 1
        if ProcessInfo.processInfo.systemUptime - lastCheckpoint >= 2 { try checkpoint() }
    }

    private func delta(_ totals: [String: Int], since baseline: [String: Int]) -> [String: Int] {
        var changes: [String: Int] = [:]
        for (kind, total) in totals {
            let count = total - baseline[kind, default: 0]
            if count > 0 { changes[kind] = count }
        }
        return changes
    }

    private func checkpoint(
        at target: URL? = nil,
        endTime: Date? = nil,
        startTime: Date? = nil,
        segmentStatus: DiagnosticStatus? = nil,
        dropped: [String: Int]? = nil,
        failed: [String: Int]? = nil,
        recordCounts: [String: Int]? = nil,
        lastSequence: UInt64? = nil
    ) throws {
        guard let destination = target ?? directory else { return }
        let status = segmentStatus ?? status()
        let segmentDropped = dropped ?? delta(status.dropped, since: droppedAtLastSeal)
        let segmentFailed = failed ?? delta(status.failed, since: failedAtLastSeal)
        let manifest: [String: Any] = [
            "segmentDropped": segmentDropped, "segmentFailed": segmentFailed,
            "schemaVersion": 3, "format": "prts-recording", "launchID": launchID,
            "recordCounts": recordCounts ?? streamCounts,
            "lastSequence": lastSequence ?? sequence,
            "buildConfiguration": "Dev", "createdAt": (startTime ?? openedAt).timeIntervalSince1970,
            "updatedAt": Date().timeIntervalSince1970,
            "endedAt": endTime.map { $0.timeIntervalSince1970 as Any } ?? NSNull(),
            "finalized": endTime != nil,
            "complete": endTime != nil && segmentFailed.isEmpty && segmentDropped.isEmpty,
            "status": try JSONSerialization.jsonObject(with: DiagnosticJSON.encode(status)),
            "video": [
                "codec": "h264", "targetBitsPerSecond": 1_000_000,
                "resolution": "native", "timing": "source monotonic timestamps",
            ],
            "coordinateConvention": "ARKit gravity world; meters; camera forward -Z",
            "replayBoundary":
                "Application sensor inputs and outputs; not private ARKit SLAM internals. RGB is lossy. Gaps and unfinished tails must be reported.",
            "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
                as? String ?? "",
            "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
            "os": ProcessInfo.processInfo.operatingSystemVersionString,
            "commit": Bundle.main.object(forInfoDictionaryKey: "PRTSCommit") as? String
                ?? "unavailable",
        ]
        try JSONSerialization.data(
            withJSONObject: manifest,
            options: [.prettyPrinted, .sortedKeys]
        )
        .write(to: destination.appendingPathComponent("manifest.json"), options: .atomic)
        if target == nil { lastCheckpoint = ProcessInfo.processInfo.systemUptime }
    }

    #endif

    func noteLifecycle(_ name: String) {
        guard isEnabled else { return }
        lock.withLock { state.lastLifecycle = name }
        event("lifecycle", details: ["phase": name])
    }

    func requestCheckpoint() { flush() }

    func flush(lifecycle: String? = nil, completion: @escaping @Sendable () -> Void = {}) {
        #if PRTS_DEV
        if isEnabled {
            if let lifecycle { noteLifecycle(lifecycle) }
            queue.async { [self] in
                flushHandles()
                completion()
            }
            return
        }
        #endif
        completion()
    }

    func flushSynchronously(lifecycle: String) {
        #if PRTS_DEV
        guard isEnabled else { return }
        noteLifecycle(lifecycle)
        queue.sync { flushHandles() }
        #endif
    }

    #if PRTS_DEV
    private func flushHandles() {
        for handle in handles.values {
            do { try handle.synchronize() } catch { fail(error, kind: "flush") }
        }
        do { try checkpoint() } catch { fail(error, kind: "flush") }
    }

    /// Closes a segment without changing camera intent. Subsequent inputs open a new segment.
    private func seal(completion: @escaping @Sendable () -> Void) {
        let previous = directory
        let previousOpenedAt = openedAt
        let endedAt = Date()
        for handle in handles.values {
            do { try handle.synchronize() } catch { fail(error, kind: "flush") }
            do { try handle.close() } catch { fail(error, kind: "close") }
        }
        handles.removeAll()
        let sealedStatus = lock.withLock {
            let snapshot = state
            state.error = nil
            return snapshot
        }
        let sealedDrops = delta(sealedStatus.dropped, since: droppedAtLastSeal)
        let sealedFailures = delta(sealedStatus.failed, since: failedAtLastSeal)
        if previous != nil {
            droppedAtLastSeal = sealedStatus.dropped
            failedAtLastSeal = sealedStatus.failed
        }
        let sealedCounts = streamCounts
        let sealedSequence = sequence
        if let video { finishVideo(video) }
        video = nil
        directory = nil
        let sealed = finalizations
        let next = VideoFinalizations()
        finalizations = next
        // An export includes older sealed directories. Finish their manifests in seal order.
        next.group.enter()
        sealed.group.notify(queue: queue) { [self] in
            defer {
                next.group.leave()
                completion()
            }
            guard let previous else { return }
            var segmentStatus = sealedStatus
            var failed = sealedFailures
            if let error = sealed.lastError {
                failed["video_finalize", default: 0] += sealed.lateFailures
                segmentStatus.failed["video_finalize", default: 0] += sealed.lateFailures
                segmentStatus.error = error
            }
            func finalize() throws {
                try checkpoint(
                    at: previous,
                    endTime: endedAt,
                    startTime: previousOpenedAt,
                    segmentStatus: segmentStatus,
                    dropped: sealedDrops,
                    failed: failed,
                    recordCounts: sealedCounts,
                    lastSequence: sealedSequence
                )
            }
            do {
                try finalize()
            } catch {
                failedAtLastSeal["seal", default: 0] += 1
                lock.withLock { state.failed["seal", default: 0] += 1 }
                failed["seal", default: 0] += 1
                segmentStatus.failed["seal", default: 0] += 1
                segmentStatus.error = error.localizedDescription
                try? finalize()
            }
        }
    }
    #endif

    func suspend(completion: @escaping @Sendable () -> Void = {}) {
        guard isEnabled else {
            completion()
            return
        }
        #if PRTS_DEV
        event("recording_segment_stopped", details: ["reason": "system_background"])
        queue.async { [self] in seal(completion: completion) }
        #endif
    }

    func export(completion: @escaping @Sendable (Result<URL, Error>) -> Void) {
        #if PRTS_DEV
        guard isEnabled else {
            completion(.failure(RecordingError.disabled))
            return
        }
        guard
            lock.withLock({
                if maintenance { return false }
                maintenance = true
                return true
            })
        else {
            completion(.failure(RecordingError.busy))
            return
        }
        queue.async { [self] in
            // Enumerate before rotating so new data cannot enter the immutable export set.
            let included: [URL]
            do {
                included = try FileManager.default.contentsOfDirectory(
                    at: root,
                    includingPropertiesForKeys: [.isDirectoryKey]
                ).filter { try $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true }
            } catch CocoaError.fileReadNoSuchFile {
                included = []
            } catch {
                lock.withLock { maintenance = false }
                completion(.failure(error))
                return
            }
            if directory != nil, !included.isEmpty, valid(admissionGeneration, kind: "events") {
                let uptime = ProcessInfo.processInfo.systemUptime
                let date = Date()
                do {
                    try prepare()
                    try write(
                        Self.eventPacket(
                            "export_requested",
                            details: [:],
                            uptime: uptime,
                            date: date
                        ),
                        stream: "events",
                        received: uptime,
                        wallTime: date.timeIntervalSince1970
                    )
                } catch { fail(error, kind: "events") }
            }
            seal { [self] in
                exportQueue.async { [self] in
                    defer { lock.withLock { maintenance = false } }
                    do {
                        guard !included.isEmpty else { throw RecordingError.noData }
                        let url = try RecordingArchive.create(from: included)
                        completion(.success(url))
                    } catch { completion(.failure(error)) }
                }
            }
        }
        #else
        completion(.failure(RecordingError.disabled))
        #endif
    }

    /// Close admission before stopping producers; deletion waits for their cancellation barriers.
    func clear(
        afterStopping: @escaping @Sendable () async -> Void = {},
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) {
        guard isEnabled else {
            completion(.failure(RecordingError.disabled))
            return
        }
        #if PRTS_DEV
        guard
            lock.withLock({
                if maintenance { return false }
                maintenance = true
                clearing = true
                generation &+= 1
                return true
            })
        else {
            completion(.failure(RecordingError.busy))
            return
        }
        Task { [self] in
            await afterStopping()
            queue.async { [self] in
                seal { [self] in
                    do {
                        let documents = root.deletingLastPathComponent()
                        let targets =
                            [root, RecordingArchive.root]
                            + ["DevDiagnostics", "Sessions", "Diagnostics"].map {
                                documents.appendingPathComponent($0, isDirectory: true)
                            }
                        try Self.removeRecordingDirectories(targets)
                        droppedAtLastSeal = [:]
                        failedAtLastSeal = [:]
                        lastCapacityCheck = 0
                        lock.withLock {
                            let pending = state.pending
                            let pendingBytes = state.pendingBytes
                            state = DiagnosticStatus()
                            state.pending = pending
                            state.pendingBytes = pendingBytes
                            clearing = false
                            capacityRetryAt = 0
                            maintenance = false
                        }
                        event("recording_started", details: ["reason": "clear_completed"])
                        completion(.success(()))
                    } catch {
                        lock.withLock {
                            clearing = false
                            maintenance = false
                        }
                        fail(error, kind: "clear")
                        completion(.failure(error))
                    }
                }
            }
        }
        #endif
    }

    /// One inaccessible directory must not prevent deletion of the remaining recordings.
    static func removeRecordingDirectories(_ directories: [URL]) throws {
        var firstError: Error?
        for directory in directories {
            do {
                try FileManager.default.removeItem(at: directory)
            } catch CocoaError.fileNoSuchFile {
                continue
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
    }
}

nonisolated enum RecordingError: LocalizedError {
    case disabled, busy, noData, insufficientSpace, exportSpace, writeFailed
    case video(String)
    var errorDescription: String? {
        let key: String
        switch self {
        case .disabled: key = "recording.error.disabled"
        case .busy: key = "recording.error.busy"
        case .noData: key = "recording.error.noData"
        case .insufficientSpace: key = "recording.error.space"
        case .exportSpace: key = "recording.error.exportSpace"
        case .writeFailed: key = "recording.error.write"
        case .video: key = "recording.error.video"
        }
        return AppLocalization.interfaceString(key)
    }
}
