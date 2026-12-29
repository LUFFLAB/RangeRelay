import Foundation
@testable import RangeRelay
import XCTest

final class RangeTransferTests: XCTestCase {
    private struct Plan: RangeTransferPlan {
        var mode: RangeTransferMode = .resumable
        var totalBytes: Int64? = 8
        var savedRanges: [Range<Int64>] = []
        var onSave: @Sendable (Int64?, Bool) -> Void = { _, _ in XCTFail("Unexpected save") }

        func request(for bytes: Range<Int64>?) -> URLRequest {
            XCTFail("Unexpected request")
            return URLRequest(url: URL(fileURLWithPath: "/dev/null"))
        }

        func validate(_ response: HTTPURLResponse, for bytes: Range<Int64>?) throws {
            XCTFail("Unexpected response")
        }

        func write(_ data: Data, at offset: Int64) throws {
            XCTFail("Unexpected write")
        }

        func save(totalBytes: Int64?, complete: Bool) throws {
            onSave(totalBytes, complete)
        }
    }

    func testRejectsMalformedSavedRanges() {
        let invalid: [[Range<Int64>]] = [
            [-1..<2], [2..<2], [4..<9], [0..<4, 3..<6], [5..<8, 0..<2]
        ]
        for ranges in invalid {
            XCTAssertThrowsError(try RangeFetch(plan: Plan(savedRanges: ranges)) { _ in }) {
                XCTAssertEqual($0 as? RangeDownloadError, .invalidCheckpoint, "\(ranges)")
            }
        }
    }

    func testOnlyWholeBodyAllowsUnknownLength() throws {
        for mode in [RangeTransferMode.resumable, .replay] {
            XCTAssertThrowsError(try RangeFetch(plan: Plan(mode: mode, totalBytes: nil)) { _ in }) {
                XCTAssertEqual($0 as? RangeDownloadError, .invalidResponse)
            }
        }
        XCTAssertNoThrow(try RangeFetch(plan: Plan(mode: .whole, totalBytes: nil)) { _ in })
    }

    func testUnknownWholeBodyRejectsEmptyOrShorterResponses() throws {
        XCTAssertThrowsError(try RangeFetch.wholeLength(atEOF: 0, savedRanges: [])) {
            XCTAssertEqual($0 as? RangeDownloadError, .incomplete)
        }
        for saved in [[0..<8], [0..<4, 6..<8]] as [[Range<Int64>]] {
            XCTAssertThrowsError(try RangeFetch.wholeLength(atEOF: 4, savedRanges: saved)) {
                XCTAssertEqual($0 as? RangeDownloadError, .incomplete)
            }
            XCTAssertEqual(try RangeFetch.wholeLength(atEOF: 8, savedRanges: saved), 8)
            XCTAssertEqual(try RangeFetch.wholeLength(atEOF: 9, savedRanges: saved), 9)
        }
    }

    func testOnlyResumableTransfersSupportHandoff() throws {
        for mode in [RangeTransferMode.resumable, .replay, .whole] {
            let fetch = try RangeFetch(plan: Plan(mode: mode)) { _ in }
            XCTAssertEqual(fetch.supportsHandoff, mode == .resumable)
        }
    }

    @MainActor
    func testCompleteCheckpointIsSavedWithoutRequestingBytes() async throws {
        for ranges in [[0..<8], [0..<4, 4..<8]] as [[Range<Int64>]] {
            let saved = XCTestExpectation(description: "Saved completed checkpoint")
            let plan = Plan(savedRanges: ranges) { total, complete in
                XCTAssertEqual(total, 8)
                XCTAssertTrue(complete)
                saved.fulfill()
            }
            let transfer = RangeTransfer()
            try await transfer.start(plan) { _ in XCTFail("No new bytes were written") }
            let result = await XCTWaiter.fulfillment(of: [saved], timeout: 0)
            XCTAssertEqual(result, .completed)
            XCTAssertTrue(transfer.hasSavedBytes)
            XCTAssertFalse(transfer.hasBackgroundTransfer)
        }
    }

    @MainActor
    func testBusySessionIdentifierKeepsDeferredTransferInForeground() async throws {
        let id = UUID().uuidString
        let live = try BackgroundSessions.shared.register(id)
        defer { live.remove() }
        let transfer = RangeTransfer(backgroundIdentifier: id) { XCTFail("Unexpected handoff") }
        transfer.prepareForBackground()
        let plan = Plan(savedRanges: [0..<8]) { _, complete in XCTAssertTrue(complete) }
        try await transfer.start(plan)
        XCTAssertFalse(transfer.hasBackgroundTransfer)
        XCTAssertThrowsError(try BackgroundSessions.shared.register(id))
    }

    @MainActor
    func testCancellationBeforeStartPreventsHandoffAndSave() async throws {
        let transfer = RangeTransfer(onDeferredHandoff: { XCTFail("Unexpected handoff") })
        transfer.prepareForBackground()
        transfer.cancel()
        do {
            try await transfer.start(Plan(savedRanges: [0..<8]))
            XCTFail("Cancelled transfer succeeded")
        } catch is CancellationError {}
        XCTAssertFalse(transfer.hasBackgroundTransfer)
        XCTAssertNil(transfer.receivedFraction)
    }
}
