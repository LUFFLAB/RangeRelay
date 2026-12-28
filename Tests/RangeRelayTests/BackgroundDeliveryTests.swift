@testable import RangeRelay
import XCTest

final class BackgroundDeliveryTests: XCTestCase {
    func testSuspendedClientDrainsCompletedRangesBeforeRetrying() {
        var delivery = BackgroundDelivery()
        let due = ContinuousClock.now
        let wake = due + .seconds(800)
        var next = delivery.nextCheck(after: due, now: wake)
        XCTAssertEqual(next, wake + .seconds(5))
        delivery.begin()
        for index in 1...96 {
            let now = wake + .milliseconds(250 * index)
            if index == 40 {
                XCTAssertNotNil(delivery.nextCheck(after: now, now: now))
            }
            delivery.begin()
            delivery.end(at: now)
        }
        let blocked = wake + .seconds(30)
        next = delivery.nextCheck(after: blocked, now: blocked)
        XCTAssertEqual(next, blocked + .seconds(1))
        delivery.end(at: blocked + .seconds(1), batch: true)
        XCTAssertEqual(delivery.nextCheck(after: next, now: blocked + .seconds(1)), blocked + .seconds(6))
        XCTAssertNil(delivery.nextCheck(after: blocked + .seconds(6), now: blocked + .seconds(6)))
    }

    func testCompletedNeighborsDoNotPostponeIndividualRetries() {
        var delivery = BackgroundDelivery()
        let now = ContinuousClock.now
        XCTAssertNil(delivery.nextCheck(after: nil, now: now))
        for offset in [4, 8, 12, 16] {
            let saved = now + .seconds(offset)
            delivery.begin()
            XCTAssertNotNil(delivery.nextCheck(after: saved, now: saved))
            delivery.end(at: saved)
            let due = saved + .seconds(1)
            XCTAssertNil(delivery.nextCheck(after: due, now: due))
        }
    }
}
