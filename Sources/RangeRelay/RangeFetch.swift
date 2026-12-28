import Foundation

/// Serializes access to byte ranges, outstanding tasks, the file handle and completion.
/// This lock never calls into the owning client or user progress handler.
final class RangeFetch: @unchecked Sendable {
    private var plan: any RangeTransferPlan
    private let mode: RangeTransferMode
    private let saveEachPiece: Bool
    private var total: Int64?
    private var written: Int64
    let supportsHandoff: Bool
    private var rejected: [Int: Int] = [:]
    private let onProgress: @Sendable (DownloadProgress) -> Void
    var continuation: CheckedContinuation<Void, Error>?

    private struct Piece {
        var start: Int64
        var end: Int64
        var attempts = 0
        var retryAfter: Date?

        var length: Int64 { end + 1 - start }

        mutating func split(after length: Int64) -> Piece {
            var remainder = self
            remainder.start += length
            end = remainder.start - 1
            return remainder
        }
    }

    private struct Lane {
        let task: URLSessionTask
        let piece: Piece
        var offset: Int64
        var received: Int64 = 0
        var lastProgress: ContinuousClock.Instant?
    }

    private let lock = NSLock()
    private var pending: [Piece] = []
    private var lanesInFlight: [Int: Lane] = [:]
    private var background: URLSession?
    private var takeoverSession: URLSession?
    private var stallWatch: Task<Void, Never>?
    private let stallInterval = BackgroundDelivery.stallInterval
    private var delivery = BackgroundDelivery()
    private var lastActivity = ContinuousClock.now
    private var delayed: [Int64: Piece] = [:]
    private let initialBytes: Int64
    private var lastReport: ContinuousClock.Instant?
    private let chunk: Int64 = 1024 * 1024
    private let lanes = 6
    private let maxAttempts = 6

    var hasSavedBytes: Bool { lock.withLock { written > 0 } }
    var isHandedOff: Bool { lock.withLock { background != nil } }
    var isSettled: Bool { lock.withLock { continuation == nil } }

    var receivedFraction: Double? {
        lock.withLock {
            guard background != nil, continuation != nil, let total else { return nil }
            var bytes = written
            for lane in lanesInFlight.values {
                guard lane.received > 0, lane.offset == lane.piece.start,
                      let http = lane.task.response as? HTTPURLResponse, http.statusCode == 206,
                      (try? validate(http, piece: lane.piece)) != nil else { continue }
                bytes += min(lane.received, lane.piece.length)
            }
            return Double(bytes) / Double(total)
        }
    }

    init(plan: some RangeTransferPlan, saveEachPiece: Bool = false,
         onProgress: @escaping @Sendable (DownloadProgress) -> Void) throws {
        let total = plan.totalBytes
        let mode = plan.mode
        guard total.map({ $0 > 0 && $0 < Int64.max }) ?? (mode == .whole) else {
            throw RangeDownloadError.invalidResponse
        }
        let end = total ?? Int64.max
        var offset: Int64 = 0
        var saved: Int64 = 0
        for range in plan.savedRanges {
            guard !range.isEmpty, range.lowerBound >= offset, range.upperBound <= end else {
                throw RangeDownloadError.invalidCheckpoint
            }
            saved += range.upperBound - range.lowerBound
            offset = range.upperBound
        }
        self.plan = plan
        self.saveEachPiece = saveEachPiece
        self.onProgress = onProgress
        self.mode = mode
        self.total = total
        self.supportsHandoff = mode == .resumable
        self.initialBytes = saved
        self.written = saved

        offset = 0
        if supportsHandoff {
            for range in plan.savedRanges {
                enqueue(offset..<range.lowerBound)
                offset = range.upperBound
            }
        }
        enqueue(offset..<end)
        pending.reverse()
    }

    private func enqueue(_ range: Range<Int64>) {
        guard !range.isEmpty else { return }
        pending.append(Piece(start: range.lowerBound, end: range.upperBound - 1))
    }

    func kick(_ session: URLSession) {
        lock.lock()
        defer { lock.unlock() }
        fill(session)
    }

    // Switch transports without marking in-flight bytes as saved.
    func handOff(to session: URLSession) {
        lock.lock()
        defer { lock.unlock() }
        takeoverSession = nil
        guard supportsHandoff, continuation != nil, background == nil else { return }
        background = session
        lastActivity = .now
        stallWatch = Task { [weak self] in
            var deadline: ContinuousClock.Instant?
            while let next = self?.checkForStall(after: deadline) {
                deadline = next
                do { try await Task.sleep(until: next, clock: .continuous) } catch { return }
            }
        }
        restartLanes(session)
    }

    func prepareForForeground(_ session: URLSession) {
        lock.withLock {
            guard background != nil, continuation != nil, takeoverSession == nil else { return }
            takeoverSession = session
            lastActivity = .now
        }
    }

    func received(_ task: URLSessionDownloadTask, total: Int64) {
        lock.withLock {
            guard owns(task), let lane = lanesInFlight[task.taskIdentifier],
                  rejected[task.taskIdentifier] == nil else { return }
            if let response = task.response, lane.lastProgress == nil,
               !acceptResponse(response, lane: lane) {
                task.cancel()
                return
            }
            recordActivity(task, total: total)
        }
    }

    private func recordActivity(_ task: URLSessionTask, total: Int64) {
        guard var lane = lanesInFlight[task.taskIdentifier], lane.task === task, rejected[task.taskIdentifier] == nil else { return }
        if total > lane.received {
            lane.received = total
            lastActivity = .now
        } else if lane.lastProgress != nil || task.response == nil {
            return
        }
        lane.lastProgress = .now
        lanesInFlight[task.taskIdentifier] = lane
    }

    func beginDelivery() {
        lock.withLock { delivery.begin() }
    }

    func endDelivery(batch: Bool = false) {
        lock.withLock {
            lastActivity = .now
            delivery.end(at: lastActivity, batch: batch)
        }
    }

    private func checkForStall(after expected: ContinuousClock.Instant?) -> ContinuousClock.Instant? {
        lock.withLock {
            guard !Task.isCancelled, let background, continuation != nil else { return nil }
            for lane in lanesInFlight.values {
                recordActivity(lane.task, total: lane.task.countOfBytesReceived)
            }
            if let next = delivery.nextCheck(after: expected, now: .now) { return next }
            guard let takeoverSession else { return retryStalledPieces(background) }
            let deadline = lastActivity + stallInterval
            guard deadline <= .now else { return deadline }
            stallWatch = nil
            self.takeoverSession = nil
            self.background = nil
            restartLanes(takeoverSession)
            return nil
        }
    }

    // With the app running, retry a stalled range independently of its neighbors.
    private func retryStalledPieces(_ session: URLSession) -> ContinuousClock.Instant? {
        let now = ContinuousClock.now
        var next = now + stallInterval
        let lastPiece = pending.isEmpty && lanesInFlight.count == 1 && written > initialBytes
        for (id, lane) in lanesInFlight {
            let waitingSince = lastPiece && lane.piece.attempts == 0 ? lastActivity : nil
            guard rejected[id] == nil, let lastProgress = lane.lastProgress ?? waitingSince, lane.task.state == .running,
                  lane.piece.attempts + 1 < maxAttempts,
                  lane.received < lane.piece.end + 1 - lane.piece.start, lane.offset <= lane.piece.end else { continue }
            if let retryAfter = lane.piece.retryAfter, retryAfter > .now { continue }
            let deadline = lastProgress + stallInterval
            guard deadline <= now else {
                next = min(next, deadline)
                continue
            }
            lanesInFlight.removeValue(forKey: id)
            lane.task.cancel()
            retry(lane, error: URLError(.timedOut), session: session, split: true)
            if continuation == nil { return nil }
        }
        return next
    }

    private func restartLanes(_ session: URLSession) {
        for lane in lanesInFlight.values {
            lane.task.cancel()
            if lane.offset <= lane.piece.end {
                var remaining = lane.piece
                remaining.start = lane.offset
                pending.append(remaining)
            }
        }
        lanesInFlight.removeAll()
        rejected.removeAll()
        pending.append(contentsOf: delayed.values)
        delayed.removeAll()
        fill(session)
    }

    func failDownload(_ task: URLSessionDownloadTask, error: Error) {
        lock.withLock {
            if owns(task) { settle(error) }
        }
    }

    // Session-local task identifiers can be reused after a handoff.
    private func owns(_ task: URLSessionTask) -> Bool {
        lanesInFlight[task.taskIdentifier]?.task === task
    }

    func cancel() {
        lock.withLock { settle(CancellationError()) }
    }

    func accept(_ task: URLSessionTask, response: URLResponse) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard owns(task), let lane = lanesInFlight[task.taskIdentifier],
              rejected[task.taskIdentifier] == nil else { return false }
        return acceptResponse(response, lane: lane)
    }

    private func acceptResponse(_ response: URLResponse, lane: Lane) -> Bool {
        guard let http = response as? HTTPURLResponse else {
            settle(RangeDownloadError.invalidResponse)
            return false
        }
        let status = http.statusCode
        if status != (mode == .whole ? 200 : 206) {
            if plan.shouldRetry(statusCode: status), mode != .whole, status != 200 {
                rejected[lane.task.taskIdentifier] = status
            } else if status == 412 {
                settle(RangeDownloadError.sourceChanged)
            } else {
                settle(RangeDownloadError.httpStatus(status))
            }
            return false
        }
        do {
            try validate(http, piece: lane.piece)
            return true
        } catch {
            settle(error)
            return false
        }
    }

    private func validate(_ response: HTTPURLResponse, piece: Piece) throws {
        try plan.validate(response, for: mode == .whole ? nil : piece.start..<(piece.end + 1))
    }

    func write(task: URLSessionTask, data: Data) {
        lock.lock()
        var report: DownloadProgress?
        defer {
            lock.unlock()
            if let report { onProgress(report) }
        }
        guard !data.isEmpty, owns(task), rejected[task.taskIdentifier] == nil, var lane = lanesInFlight[task.taskIdentifier] else { return }
        guard Int64(data.count) <= lane.piece.end + 1 - lane.offset else {
            settle(RangeDownloadError.incomplete)
            return
        }
        do {
            try plan.write(data, at: lane.offset)
            lane.offset += Int64(data.count)
            lanesInFlight[task.taskIdentifier] = lane
            if supportsHandoff {
                written += Int64(data.count)
            } else {
                written = plan.savedRanges.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }
            }
            let finishedPiece = saveEachPiece && lane.offset > lane.piece.end
            if background == nil, written != total, !finishedPiece, let lastReport,
               ContinuousClock.now - lastReport < .milliseconds(150) { return }
            try plan.save(totalBytes: total, complete: false)
            if background != nil { lastActivity = .now }
            lastReport = .now
            guard let total, written > initialBytes else { return }
            report = DownloadProgress(savedBytes: written, totalBytes: total)
        } catch {
            settle(error)
        }
    }

    static func wholeLength(atEOF offset: Int64, savedRanges: [Range<Int64>]) throws -> Int64 {
        guard offset > 0, offset >= (savedRanges.last?.upperBound ?? 0) else {
            throw RangeDownloadError.incomplete
        }
        return offset
    }

    func finishedTask(_ task: URLSessionTask, error: Error?, session: URLSession) {
        lock.lock()
        defer { lock.unlock() }
        guard owns(task), let lane = lanesInFlight.removeValue(forKey: task.taskIdentifier) else { return }
        let rejectedStatus = rejected.removeValue(forKey: task.taskIdentifier)
        if mode == .whole, total == nil, error == nil, rejectedStatus == nil {
            do {
                total = try Self.wholeLength(atEOF: lane.offset, savedRanges: plan.savedRanges)
            } catch {
                return settle(error)
            }
        }
        if error == nil, rejectedStatus == nil, let total, lane.offset == min(lane.piece.end + 1, total) {
            fill(session)
            return
        }
        if let rejectedStatus {
            retry(lane, error: RangeDownloadError.httpStatus(rejectedStatus), session: session)
        } else {
            retry(lane, error: error ?? RangeDownloadError.incomplete, session: session)
        }
    }

    private func retry(_ lane: Lane, error: Error, session: URLSession, split: Bool = false) {
        var rest = lane.piece
        rest.attempts = plan.resetsRetryCountOnProgress && lane.offset > rest.start ? 0 : rest.attempts + 1
        rest.start = lane.offset
        guard mode != .whole, rest.start <= rest.end, rest.attempts < maxAttempts else {
            settle(error)
            return
        }
        let delay = rest.attempts == 0 ? 0.2 : min(pow(2, Double(rest.attempts - 1)), 8)
        rest.retryAfter = Date().addingTimeInterval(delay)
        guard !delayIfNeeded(rest, session: session) else { return }
        let length = rest.end + 1 - rest.start
        if split, length >= chunk * 2 {
            pending.append(rest.split(after: length / 2))
        }
        pending.append(rest)
        fill(session)
    }

    private func delayIfNeeded(_ piece: Piece, session: URLSession) -> Bool {
        guard background == nil, let retryAfter = piece.retryAfter, retryAfter > .now else { return false }
        delayed[piece.start] = piece
        DispatchQueue.global().asyncAfter(deadline: .now() + retryAfter.timeIntervalSinceNow) { [weak self, start = piece.start] in
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            guard self.delayed[start]?.retryAfter == retryAfter, let rest = self.delayed.removeValue(forKey: start) else { return }
            self.pending.append(rest)
            self.fill(session)
        }
        return true
    }

    private func fill(_ session: URLSession) {
        guard continuation != nil else { return }
        // Queue larger requests before suspension. The system decides actual concurrency.
        let limit = background == nil ? lanes : 128
        let chunk = background == nil ? self.chunk : max(self.chunk * 8, (total ?? 0) / 96 + 1)
        while lanesInFlight.count < limit, var piece = pending.popLast() {
            if delayIfNeeded(piece, session: session) { continue }
            if mode != .whole, piece.end - piece.start >= chunk {
                pending.append(piece.split(after: chunk))
            }
            let request = plan.request(for: mode == .whole ? nil : piece.start..<(piece.end + 1))
            let task: URLSessionTask
            if let background {
                task = background.downloadTask(with: request)
                if let retryAfter = piece.retryAfter { task.earliestBeginDate = retryAfter }
            } else {
                task = session.dataTask(with: request)
            }
            lanesInFlight[task.taskIdentifier] = Lane(task: task, piece: piece, offset: piece.start)
            task.resume()
        }
        if lanesInFlight.isEmpty && delayed.isEmpty {
            guard let total, total > 0, written == total else { return settle(RangeDownloadError.incomplete) }
            var offset: Int64 = 0
            for range in plan.savedRanges {
                guard range.lowerBound == offset, !range.isEmpty else { return settle(RangeDownloadError.incomplete) }
                offset = range.upperBound
            }
            guard offset == total else { return settle(RangeDownloadError.incomplete) }
            settle(nil)
        }
    }

    private func settle(_ error: Error?) {
        guard let continuation else { return }
        self.continuation = nil
        stallWatch?.cancel()
        stallWatch = nil
        for lane in lanesInFlight.values { lane.task.cancel() }
        lanesInFlight.removeAll()
        delayed.removeAll()
        do {
            if written > 0 { try plan.save(totalBytes: total, complete: error == nil) }
            if let error { throw error }
            continuation.resume()
        } catch {
            background = nil
            continuation.resume(throwing: error)
        }
    }
}
