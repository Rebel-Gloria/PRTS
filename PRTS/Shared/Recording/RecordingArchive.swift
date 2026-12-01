import Foundation

#if PRTS_DEV
import zlib
#endif

nonisolated enum RecordingArchive {
    static let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("RecordingExports", isDirectory: true)

    static func removePreviousExports(at directory: URL = root) throws {
        let files = FileManager.default
        if files.fileExists(atPath: directory.path) {
            try files.removeItem(at: directory)
        }
    }

    #if PRTS_DEV
    static func create(from directories: [URL]) throws -> URL {
        let files = FileManager.default
        let keys: Set<URLResourceKey> = [.fileSizeKey, .isDirectoryKey, .isRegularFileKey]
        var entries: [(file: URL, name: String, size: UInt64)] = []
        func collect(_ directory: URL, prefix: String) throws {
            for file in try files.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: Array(keys)
            ) {
                let values = try file.resourceValues(forKeys: keys)
                let name = prefix + "/" + file.lastPathComponent
                if values.isDirectory == true {
                    try collect(file, prefix: name)
                } else if values.isRegularFile == true, let size = values.fileSize {
                    entries.append((file, name, UInt64(size)))
                }
            }
        }
        for directory in directories {
            try collect(directory, prefix: directory.lastPathComponent)
        }
        guard !entries.isEmpty else { throw RecordingError.noData }
        let available = try files.temporaryDirectory.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey
        ]).volumeAvailableCapacityForImportantUsage
        let sourceBytes = entries.reduce(UInt64(0)) { $0 + $1.size }
        if let available, available < Int64(sourceBytes) + 256 * 1024 * 1024 {
            throw RecordingError.exportSpace
        }

        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let stamp = RecordingTimestamp.shared.string(from: Date()).replacingOccurrences(
            of: ":",
            with: "-"
        )
        let url = root.appendingPathComponent("PRTS-\(stamp)-\(UUID().uuidString).zip")
        guard files.createFile(atPath: url.path, contents: nil) else {
            throw RecordingError.writeFailed
        }
        do {
            let output = try FileHandle(forWritingTo: url)
            var writer = StoredZIP(output: output)
            for entry in entries {
                try writer.append(file: entry.file, name: entry.name, size: entry.size)
            }
            try writer.finish()
            try output.close()
            return url
        } catch {
            try? files.removeItem(at: url)
            throw error
        }
    }
    #endif
}

#if PRTS_DEV
/// Single-disk ZIP_STORED. Only the central directory is retained between entries.
nonisolated private struct StoredZIP {
    let output: FileHandle
    var directory = Data()
    var count: UInt64 = 0

    mutating func append(file: URL, name: String, size: UInt64) throws {
        let filename = Data(name.utf8)
        guard let nameLength = UInt16(exactly: filename.count) else {
            throw RecordingError.writeFailed
        }
        let start = try output.offset()
        let largeSize = size >= UInt32.max
        let largeOffset = start >= UInt32.max
        let version: UInt16 = largeSize || largeOffset ? 45 : 20
        let size32 = UInt32(clamping: size)
        var sizes = Data()
        if largeSize { sizes.fields(size, size) }

        // Both headers share version, UTF-8 flag, stored method, DOS time/date and sizes.
        func fields(crc: UInt32, extra: Data) -> Data {
            var data = Data()
            data.fields(version, 0x0800, 0, 0, 0x0021)
            data.fields(crc, size32, size32)
            data.fields(nameLength, UInt16(extra.isEmpty ? 0 : 4 + extra.count))
            return data
        }
        func nameAndExtra(_ extra: Data) -> Data {
            var data = filename
            if !extra.isEmpty {
                data.fields(UInt16(1), UInt16(extra.count))
                data.append(extra)
            }
            return data
        }

        var local = Data()
        local.fields(UInt32(0x04034b50))
        local.append(fields(crc: 0, extra: sizes))
        local.append(nameAndExtra(sizes))
        try output.write(contentsOf: local)
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        var crc: uLong = 0
        var copied: UInt64 = 0
        while true {
            let bytes = try autoreleasepool {
                guard let chunk = try input.read(upToCount: 64 * 1024), !chunk.isEmpty else {
                    return 0
                }
                crc = chunk.withUnsafeBytes {
                    crc32(crc, $0.bindMemory(to: UInt8.self).baseAddress, uInt(chunk.count))
                }
                try output.write(contentsOf: chunk)
                return chunk.count
            }
            if bytes == 0 { break }
            copied += UInt64(bytes)
        }
        guard copied == size else { throw RecordingError.writeFailed }

        // Fill in the CRC after the single pass over the source.
        let end = try output.offset()
        try output.seek(toOffset: start + 14)
        var checksum = Data()
        checksum.fields(UInt32(crc))
        try output.write(contentsOf: checksum)
        try output.seek(toOffset: end)

        if largeOffset { sizes.fields(start) }
        directory.fields(UInt32(0x02014b50))
        directory.fields(version)
        directory.append(fields(crc: UInt32(crc), extra: sizes))
        directory.fields(UInt16(0), 0, 0)  // Comment length, disk and internal attributes.
        directory.fields(UInt32(0), UInt32(clamping: start))
        directory.append(nameAndExtra(sizes))
        count += 1
    }

    func finish() throws {
        let start = try output.offset()
        let size = UInt64(directory.count)
        try output.write(contentsOf: directory)
        var end = Data()
        if count >= UInt16.max || start >= UInt32.max || size >= UInt32.max {
            end.fields(UInt32(0x06064b50))
            end.fields(UInt64(44))
            end.fields(UInt16(45), 45)
            end.fields(UInt32(0), 0)
            end.fields(count, count, size, start)
            end.fields(UInt32(0x07064b50), 0)
            end.fields(start + size)
            end.fields(UInt32(1))
        }
        end.fields(UInt32(0x06054b50))
        end.fields(UInt16(0), 0, UInt16(clamping: count), UInt16(clamping: count))
        end.fields(UInt32(clamping: size), UInt32(clamping: start))
        end.fields(UInt16(0))
        try output.write(contentsOf: end)
    }
}

extension Data {
    fileprivate nonisolated mutating func fields<T: FixedWidthInteger>(_ values: T...) {
        for value in values {
            Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
        }
    }
}
#endif
