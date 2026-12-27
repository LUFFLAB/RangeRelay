import Foundation
import RangeRelay
import XCTest

final class RangeDownloadTests: XCTestCase {
    @MainActor
    func testCancellationBeforeStartMakesNoRequest() async throws {
        let source = URL(string: "https://example.org/archive")!
        let download = RangeDownload(from: source, to: FileManager.default.temporaryDirectory)
        download.prepareForBackground()
        download.prepareForForeground()
        download.cancel()
        download.cancel()
        do {
            try await download.start()
            XCTFail("Cancelled download succeeded")
        } catch is CancellationError {}
        XCTAssertNil(download.receivedFraction)
        XCTAssertFalse(download.handleEvents(forBackgroundURLSession: "unrelated") {
            XCTFail("An unrelated session was claimed")
        })
    }

    @MainActor
    func testInvalidSourceAndRepeatedStart() async throws {
        let url = FileManager.default.temporaryDirectory
        let download = RangeDownload(from: url, to: url)
        for expected in [RangeDownloadError.invalidURL, .alreadyStarted] {
            do {
                try await download.start()
                XCTFail("Unexpected success")
            } catch {
                XCTAssertEqual(error as? RangeDownloadError, expected)
            }
        }
    }

    @MainActor
    func testExistingDestinationIsPreservedBeforeNetworkAccess() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let data = Data([42])
        try data.write(to: file)
        let download = RangeDownload(from: URL(string: "https://example.org/archive")!, to: file)
        do {
            try await download.start()
            XCTFail("Replaced an existing file")
        } catch RangeDownloadError.destinationExists {}
        XCTAssertThrowsError(try RangeDownload.discardPartialDownload(at: file))
        XCTAssertEqual(try Data(contentsOf: file), data)
    }
}
