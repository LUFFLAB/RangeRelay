import Foundation

/// Only ranges that have been successfully written count toward progress.
/// The file length can include holes left by out-of-order responses.
struct TransferCheckpoint: Codable, Sendable {
    private var version = 1
    let resource: Resource
    private(set) var ranges: [Range<Int64>] = []

    init(resource: Resource) {
        self.resource = resource
    }

    var total: Int64 { resource.total }
    var written: Int64 { ranges.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) } }

    static func load(for file: URL) throws -> Self? {
        let metadata = file.appendingPathExtension("json")
        guard try managedFileSize(metadata) != nil else { return nil }
        let data = try Data(contentsOf: metadata)
        guard let saved = try? JSONDecoder().decode(Self.self, from: data),
              saved.version == 1, saved.total > 0,
              let size = try managedFileSize(file), size <= saved.total else {
            throw RangeDownloadError.invalidCheckpoint
        }

        // A crash may leave bytes beyond the last saved range. They are untrusted
        // until a subsequent response writes them again.
        var previousEnd: Int64 = -1
        for range in saved.ranges {
            guard range.lowerBound > previousEnd, !range.isEmpty, range.upperBound <= size else {
                throw RangeDownloadError.invalidCheckpoint
            }
            previousEnd = range.upperBound
        }
        return saved
    }

    /// Synchronize the payload before committing the ranges that refer to it.
    func save(for file: URL) throws {
        let metadata = file.appendingPathExtension("json")
        _ = try managedFileSize(metadata)
        try JSONEncoder().encode(self).write(to: metadata, options: .atomic)
    }

    mutating func store(_ data: Data, at offset: Int64, in handle: FileHandle) throws {
        guard offset >= 0, offset <= total, Int64(data.count) <= total - offset else {
            throw RangeDownloadError.incomplete
        }
        guard !data.isEmpty else { return }

        let incoming = offset..<(offset + Int64(data.count))
        let first = ranges.firstIndex { $0.upperBound >= offset } ?? ranges.endIndex
        var last = first
        var merged = incoming

        // Check every overlap before writing anything, even when one response
        // bridges multiple disjoint ranges.
        while last < ranges.endIndex, ranges[last].lowerBound <= incoming.upperBound {
            let range = ranges[last]
            let overlap = range.clamped(to: incoming)
            if !overlap.isEmpty {
                try handle.seek(toOffset: UInt64(overlap.lowerBound))
                let start = data.startIndex + Int(overlap.lowerBound - offset)
                let bytes = try handle.read(upToCount: overlap.count)
                guard bytes == data[start..<(start + overlap.count)] else {
                    throw RangeDownloadError.sourceChanged
                }
                if overlap == incoming { return }
            }
            merged = min(merged.lowerBound, range.lowerBound)..<max(merged.upperBound, range.upperBound)
            last += 1
        }

        try handle.seek(toOffset: UInt64(offset))
        try handle.write(contentsOf: data)
        ranges.replaceSubrange(first..<last, with: [merged])
    }
}
