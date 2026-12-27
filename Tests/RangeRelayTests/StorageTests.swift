import Foundation
import XCTest
@testable import RangeRelay

final class StorageTests: XCTestCase {
    private let resource = Resource(identity: "example", etag: "\"v1\"", total: 8)

    private func destination() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root.appendingPathComponent("result.bin")
    }

    func testOverlapsAreVerifiedBeforeBridgingHoles() throws {
        let storage = try DownloadStorage(destination: destination())
        defer { withExtendedLifetime(storage) {} }
        let handle = try DownloadStorage.openPayload(storage.file)
        defer { try? handle.close() }
        var checkpoint = TransferCheckpoint(resource: resource)
        try checkpoint.store(Data([5, 6]), at: 5, in: handle)
        try checkpoint.store(Data([0, 1]), at: 0, in: handle)
        XCTAssertEqual(checkpoint.written, 4)
        XCTAssertEqual(checkpoint.ranges, [0..<2, 5..<7])

        let before = try Data(contentsOf: storage.file)
        XCTAssertThrowsError(try checkpoint.store(Data([1, 2, 3, 4, 9]), at: 1, in: handle)) {
            XCTAssertEqual($0 as? RangeDownloadError, .sourceChanged)
        }
        XCTAssertEqual(try Data(contentsOf: storage.file), before)
        XCTAssertEqual(checkpoint.written, 4)
        let slice = Data(0..<8).dropFirst()
        try checkpoint.store(slice, at: 1, in: handle)
        try checkpoint.store(slice, at: 1, in: handle)
        XCTAssertEqual(checkpoint.written, resource.total)
        XCTAssertEqual(checkpoint.ranges, [0..<8])
        XCTAssertEqual(try Data(contentsOf: storage.file), Data(0..<8))
        for offset in [-1, 8, Int64.max] {
            XCTAssertThrowsError(try checkpoint.store(Data([0]), at: offset, in: handle)) {
                XCTAssertEqual($0 as? RangeDownloadError, .incomplete)
            }
        }
    }

    func testRestartTrustsOnlySavedRangesAndRejectsTruncation() throws {
        let target = try destination()
        do {
            let storage = try DownloadStorage(destination: target)
            XCTAssertNil(try TransferCheckpoint.load(for: storage.file))
            let handle = try DownloadStorage.openPayload(storage.file)
            defer { try? handle.close() }
            var checkpoint = TransferCheckpoint(resource: resource)
            try checkpoint.store(Data([3, 4]), at: 3, in: handle)
            try handle.synchronize()
            try checkpoint.save(for: storage.file)
            try checkpoint.store(Data([6, 7]), at: 6, in: handle)
        }
        let storage = try DownloadStorage(destination: target)
        let saved = try XCTUnwrap(TransferCheckpoint.load(for: storage.file))
        XCTAssertEqual(saved.resource, resource)
        XCTAssertEqual(saved.ranges, [3..<5])
        XCTAssertEqual(saved.written, 2)
        try Data([0]).write(to: storage.file)
        XCTAssertThrowsError(try TransferCheckpoint.load(for: storage.file)) {
            XCTAssertEqual($0 as? RangeDownloadError, .invalidCheckpoint)
        }
    }

    func testDamagedMetadataIsRejectedAndCanBeDiscarded() throws {
        let storage = try DownloadStorage(destination: destination())
        let metadata = storage.file.appendingPathExtension("json")
        try Data(0..<8).write(to: storage.file)
        let encoded = try JSONEncoder().encode(TransferCheckpoint(resource: resource))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        for ranges in [[[-1, 1]], [[0, 9]], [[3, 3]], [[4, 5], [0, 3]], [[0, 4], [3, 6]]] {
            json["ranges"] = ranges
            try JSONSerialization.data(withJSONObject: json).write(to: metadata)
            XCTAssertThrowsError(try TransferCheckpoint.load(for: storage.file)) {
                XCTAssertEqual($0 as? RangeDownloadError, .invalidCheckpoint)
            }
        }
        try Data("invalid".utf8).write(to: metadata)
        XCTAssertThrowsError(try TransferCheckpoint.load(for: storage.file))
        try storage.discard()
        XCTAssertFalse(FileManager.default.fileExists(atPath: storage.file.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: metadata.path))
    }

    func testUnusedLeaseCleansUpAndRejectsRedirectedDirectory() throws {
        let target = try destination()
        let directory: URL
        do {
            let storage = try DownloadStorage(destination: target)
            directory = storage.file.deletingLastPathComponent()
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        let parent = target.deletingLastPathComponent()
        let other = parent.appendingPathComponent("payload")
        try Data([42]).write(to: other)
        try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: parent)
        XCTAssertThrowsError(try DownloadStorage(destination: target)) {
            XCTAssertEqual($0 as? RangeDownloadError, .invalidDestination)
        }
        XCTAssertEqual(try Data(contentsOf: other), Data([42]))
    }

    func testDanglingDestinationLinkIsNeverReplaced() throws {
        let target = try destination()
        let other = target.appendingPathExtension("missing")
        try FileManager.default.createSymbolicLink(at: target, withDestinationURL: other)
        XCTAssertThrowsError(try DownloadStorage(destination: target)) {
            XCTAssertEqual($0 as? RangeDownloadError, .destinationExists)
        }
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: target.path), other.path)
    }

    func testParentAliasContendsForTheSameLease() throws {
        let target = try destination()
        let parent = target.deletingLastPathComponent()
        let alias = parent.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: parent)
        let storage = try DownloadStorage(destination: target)
        defer { withExtendedLifetime(storage) {} }
        XCTAssertThrowsError(try DownloadStorage(destination: alias.appendingPathComponent(target.lastPathComponent))) {
            XCTAssertEqual($0 as? RangeDownloadError, .destinationBusy)
        }
        XCTAssertNoThrow(try DownloadStorage(destination: parent.appendingPathComponent("other")))
    }

    func testPublicationIsExclusiveEvenIfDestinationAppearsDuringDownload() throws {
        let target = try destination()
        let storage = try DownloadStorage(destination: target)
        try Data([0, 1]).write(to: storage.file)
        try Data([9]).write(to: target)
        XCTAssertThrowsError(try storage.publish(expectedSize: 2)) {
            XCTAssertEqual($0 as? RangeDownloadError, .destinationExists)
        }
        XCTAssertEqual(try Data(contentsOf: target), Data([9]))
        XCTAssertEqual(try Data(contentsOf: storage.file), Data([0, 1]))
        try storage.discard()
        XCTAssertEqual(try Data(contentsOf: target), Data([9]))
        XCTAssertThrowsError(try DownloadStorage(destination: target)) {
            XCTAssertEqual($0 as? RangeDownloadError, .destinationExists)
        }
    }

    func testTruncatedPayloadIsNotPublished() throws {
        let target = try destination()
        let storage = try DownloadStorage(destination: target)
        try Data(0..<8).write(to: storage.file)
        let handle = try DownloadStorage.openPayload(storage.file)
        try handle.truncate(atOffset: 7)
        try handle.close()
        XCTAssertThrowsError(try storage.publish(expectedSize: resource.total)) {
            XCTAssertEqual($0 as? RangeDownloadError, .incomplete)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertEqual(try Data(contentsOf: storage.file), Data(0..<7))
    }

    func testPublicationRemovesMetadataAndLeavesUnrelatedFilesAlone() throws {
        let target = try destination()
        let unrelated = target.appendingPathExtension("json")
        try Data([42]).write(to: unrelated)
        let storage = try DownloadStorage(destination: target)
        try Data(0..<8).write(to: storage.file)
        try TransferCheckpoint(resource: resource).save(for: storage.file)
        try storage.publish(expectedSize: resource.total)
        XCTAssertEqual(try Data(contentsOf: target), Data(0..<8))
        XCTAssertEqual(try Data(contentsOf: unrelated), Data([42]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: storage.file.path))
        XCTAssertNil(try TransferCheckpoint.load(for: storage.file))
    }

    func testLinksCannotRedirectWritesOrDiscard() throws {
        let target = try destination()
        let other = target.appendingPathExtension("original")
        try Data([42]).write(to: other)
        let scratch: URL
        do {
            let storage = try DownloadStorage(destination: target)
            scratch = storage.file
            try FileManager.default.removeItem(at: scratch)
            try FileManager.default.createSymbolicLink(at: scratch, withDestinationURL: other)
            XCTAssertThrowsError(try DownloadStorage.openPayload(scratch))
            XCTAssertThrowsError(try storage.discard())
        }
        XCTAssertThrowsError(try DownloadStorage(destination: target))
        try FileManager.default.removeItem(at: scratch)
        try FileManager.default.linkItem(at: other, to: scratch)
        XCTAssertThrowsError(try DownloadStorage(destination: target))
        XCTAssertEqual(try Data(contentsOf: other), Data([42]))
    }
}
