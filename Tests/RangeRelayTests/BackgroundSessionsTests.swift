import Foundation
@testable import RangeRelay
import XCTest

final class BackgroundSessionsTests: XCTestCase {
    private func sessions() -> BackgroundSessions {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return BackgroundSessions(directory: directory)
    }

    func testOnlyAbandonedSessionsAreCancelledAndOnlyOnce() throws {
        let store = sessions()
        let live = try store.register("live")
        let other = try store.register("other")
        defer { live.remove() }
        XCTAssertThrowsError(try store.register("live"))
        let identifier = "app.transfer." + UUID().uuidString
        _ = try store.register(identifier) // Drop the lock without normal removal.
        var cancelled: [String] = []
        let nextLaunch = BackgroundSessions(directory: store.directory)
        XCTAssertEqual(nextLaunch.cancelAbandoned { cancelled.append($0) }, 1)
        XCTAssertEqual(cancelled, [identifier])
        other.remove()
        XCTAssertEqual(nextLaunch.cancelAbandoned { _ in XCTFail("Cancelled a live or closed session") }, 0)
    }

    func testSimultaneousSweepCannotClaimTheSameSession() throws {
        let store = sessions()
        _ = try store.register("abandoned")
        XCTAssertEqual(store.cancelAbandoned { id in
            XCTAssertEqual(id, "abandoned")
            XCTAssertEqual(store.cancelAbandoned { _ in XCTFail("Duplicate cancellation") }, 0)
        }, 1)
    }

    func testUnreadableAndUnownedRecordsAreIgnored() throws {
        let store = sessions()
        _ = try store.register("original")
        let manager = FileManager.default
        let files = try manager.contentsOfDirectory(at: store.directory, includingPropertiesForKeys: nil)
        let marker = try XCTUnwrap(files.first)
        let checkpoint = store.directory.appending(path: "checkpoint.json")
        try Data("original".utf8).write(to: checkpoint)
        try Data("foreign".utf8).write(to: marker)
        XCTAssertEqual(store.cancelAbandoned { _ in XCTFail("Mismatched identifier") }, 0)
        try manager.removeItem(at: marker)
        try manager.createSymbolicLink(at: marker, withDestinationURL: checkpoint)
        XCTAssertEqual(store.cancelAbandoned { _ in XCTFail("Followed link") }, 0)
        try manager.removeItem(at: marker)
        try manager.linkItem(at: checkpoint, to: marker)
        XCTAssertEqual(store.cancelAbandoned { _ in XCTFail("Accepted hard link") }, 0)
        XCTAssertEqual(try Data(contentsOf: checkpoint), Data("original".utf8))
    }

    func testLinkedCacheCannotTakeOverAnotherAppsRecords() throws {
        let app = sessions()
        let other = sessions()
        _ = try other.register("other")
        try FileManager.default.createSymbolicLink(at: app.directory, withDestinationURL: other.directory)
        XCTAssertThrowsError(try app.register("mine"))
        XCTAssertEqual(app.cancelAbandoned { _ in XCTFail("Crossed into another cache") }, 0)
        XCTAssertEqual(other.cancelAbandoned { XCTAssertEqual($0, "other") }, 1)
    }

    func testCloseLeavesAReplacementRecordAlone() throws {
        let store = sessions()
        let old = try store.register("transfer")
        let files = try FileManager.default.contentsOfDirectory(at: store.directory, includingPropertiesForKeys: nil)
        try FileManager.default.removeItem(at: XCTUnwrap(files.first))
        _ = try store.register("transfer")
        old.remove()
        XCTAssertEqual(store.cancelAbandoned { XCTAssertEqual($0, "transfer") }, 1)
    }

    func testIdentifierCannotEscapeTheDirectory() throws {
        let store = sessions()
        for id in ["", "a\0b", String(repeating: "a", count: 4097)] {
            XCTAssertThrowsError(try store.register(id))
        }
        let id = "../a/b"
        _ = try store.register(id)
        XCTAssertEqual(store.cancelAbandoned { XCTAssertEqual($0, id) }, 1)
    }
}
