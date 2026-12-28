import Foundation

/// The system may have finished a range while its delegate is still waiting to run.
/// Do not cancel that task based on a sample taken before suspension.
struct BackgroundDelivery {
    typealias Instant = ContinuousClock.Instant
    static let stallInterval: Duration = .seconds(5)
    private var pending = 0
    private var retryAfter: Instant?

    mutating func begin() {
        pending += 1
    }

    mutating func end(at now: Instant, batch: Bool = false) {
        pending -= 1
        if batch { retryAfter = now + Self.stallInterval }
    }

    func nextCheck(after deadline: Instant?, now: Instant) -> Instant? {
        if let deadline, now > deadline + .seconds(1) { return now + Self.stallInterval }
        if let retryAfter, retryAfter > now { return retryAfter }
        if pending > 0 { return now + .seconds(1) }
        return nil
    }
}
