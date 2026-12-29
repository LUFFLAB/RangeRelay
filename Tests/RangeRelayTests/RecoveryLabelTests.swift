import XCTest
@testable import RangeRelay

final class RecoveryLabelTests: XCTestCase {
    func testLabelSurvivesTheTaskDescription() throws {
        let label = RecoveryLabel(key: #"{"track":"영상/video.mp4"}"#, bytes: 8..<16)
        XCTAssertEqual(RecoveryLabel(try XCTUnwrap(label.text)), label)
    }

    func testRejectsUnusableDescriptions() throws {
        for bytes in [Range<Int64>(uncheckedBounds: (-1, 4)), 4..<4] {
            XCTAssertNil(RecoveryLabel(RecoveryLabel(key: "a", bytes: bytes).text))
        }
        for text in [nil, "", "bytes=0-1", #"{"key":"a"}"#] {
            XCTAssertNil(RecoveryLabel(text))
        }
    }
}
