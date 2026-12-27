import Foundation

/// Serializes access to byte ranges, outstanding tasks, the file handle and completion.
/// This lock never calls into the owning client or user progress handler.
final class RangeFetch: @unchecked Sendable {
    private let url: URL
    private var checkpoint: TransferCheckpoint
    private let handle: FileHandle
    private let destination: URL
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
    private let stallInterval: Duration = .seconds(5)
    private var lastActivity = ContinuousClock.now
    private var delayed: [Int64: Piece] = [:]
    private let initialBytes: Int64
    private var lastReport: ContinuousClock.Instant?
    private let chunk: Int64 = 1024 * 1024
    private let lanes = 6
    private let maxAttempts = 6

    var isSettled: Bool { lock.withLock { continuation == nil } }

    var receivedFraction: Double? {
        lock.withLock {
            guard background != nil, continuation != nil else { return nil }
            var bytes = checkpoint.written
            for lane in lanesInFlight.values {
                guard lane.received > 0, lane.offset == lane.piece.start,
                      let http = lane.task.response as? HTTPURLResponse, http.statusCode == 206,
                      (try? validate(http, piece: lane.piece)) != nil else { continue }
                bytes += min(lane.received, lane.piece.length)
            }
            return Double(bytes) / Double(checkpoint.total)
        }
    }

    init(url: URL, checkpoint: TransferCheckpoint, destination: URL,
         onProgress: @escaping @Sendable (DownloadProgress) -> Void) throws {
        self.url = url
        self.destination = destination
        self.onProgress = onProgress
        self.checkpoint = checkpoint
        self.initialBytes = checkpoint.written
        handle = try DownloadStorage.openPayload(destination)
        if checkpoint.ranges.isEmpty { try handle.truncate(atOffset: 0) }

        // Ranges can finish out of order. Schedule only holes in the saved file.
        var offset: Int64 = 0
        for range in checkpoint.ranges {
            enqueue(offset..<range.lowerBound)
            offset = range.upperBound
        }
        enqueue(offset..<checkpoint.total)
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
        guard continuation != nil, background == nil else { return }
        background = session
        lastActivity = .now
        stallWatch = Task { [weak self] in
            while let deadline = self?.checkForStall() {
                try? await Task.sleep(until: deadline, clock: .continuous)
                if ContinuousClock.now > deadline + .seconds(1) {
                    try? await Task.sleep(for: .seconds(1))
                }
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
            guard owns(task), let lane = lanesInFlight[task.taskIdentifier] else { return }
            // Background sessions may start writing a response before the final callback.
            // Stop an unexpected full-file response as soon as headers are available.
            if let response = task.response, lane.lastProgress == nil {
                do {
                    try validate(response, piece: lane.piece)
                } catch {
                    settle(error)
                    return
                }
            }
            recordActivity(task, total: total)
        }
    }

    private func recordActivity(_ task: URLSessionTask, total: Int64) {
        guard var lane = lanesInFlight[task.taskIdentifier], lane.task === task else { return }
        if total > lane.received {
            lane.received = total
            lastActivity = .now
        } else if lane.lastProgress != nil || task.response == nil {
            return
        }
        lane.lastProgress = .now
        lanesInFlight[task.taskIdentifier] = lane
    }

    private func checkForStall() -> ContinuousClock.Instant? {
        lock.withLock {
            guard !Task.isCancelled, let background, continuation != nil else { return nil }
            for lane in lanesInFlight.values {
                recordActivity(lane.task, total: lane.task.countOfBytesReceived)
            }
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
        let lastPiece = pending.isEmpty && lanesInFlight.count == 1 && checkpoint.written > initialBytes
        for (id, lane) in lanesInFlight {
            let waitingSince = lastPiece && lane.piece.attempts == 0 ? lastActivity : nil
            guard let lastProgress = lane.lastProgress ?? waitingSince, lane.task.state == .running,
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
        guard owns(task), let lane = lanesInFlight[task.taskIdentifier] else { return false }
        do {
            try validate(response, piece: lane.piece)
            return true
        } catch {
            settle(error)
            return false
        }
    }

    private func validate(_ response: URLResponse, piece: Piece) throws {
        try checkpoint.resource.validate(response, for: url, bytes: piece.start..<(piece.end + 1))
    }

    private func save() throws {
        try handle.synchronize()
        try checkpoint.save(for: destination)
    }

    func write(task: URLSessionTask, data: Data) {
        lock.lock()
        var report: DownloadProgress?
        defer {
            lock.unlock()
            if let report { onProgress(report) }
        }
        guard !data.isEmpty, owns(task), var lane = lanesInFlight[task.taskIdentifier] else { return }
        guard Int64(data.count) <= lane.piece.end + 1 - lane.offset else {
            settle(RangeDownloadError.incomplete)
            return
        }
        do {
            try checkpoint.store(data, at: lane.offset, in: handle)
            lane.offset += Int64(data.count)
            lanesInFlight[task.taskIdentifier] = lane
            let written = checkpoint.written
            if background != nil { lastActivity = .now }
            if lane.offset <= lane.piece.end, let lastReport,
               ContinuousClock.now - lastReport < .milliseconds(150) { return }
            try save()
            lastReport = .now
            report = DownloadProgress(savedBytes: written, totalBytes: checkpoint.total)
        } catch {
            settle(error)
        }
    }

    func finishedTask(_ task: URLSessionTask, error: Error?, session: URLSession) {
        lock.lock()
        defer { lock.unlock() }
        guard owns(task), let lane = lanesInFlight.removeValue(forKey: task.taskIdentifier) else { return }
        if error == nil, lane.offset == lane.piece.end + 1 {
            fill(session)
            return
        }
        retry(lane, error: error ?? RangeDownloadError.incomplete, session: session)
    }

    private func retry(_ lane: Lane, error: Error, session: URLSession, split: Bool = false) {
        var rest = lane.piece
        rest.attempts += 1
        rest.start = lane.offset
        guard rest.start <= rest.end, rest.attempts < maxAttempts else {
            settle(error)
            return
        }
        let delay = min(pow(2, Double(rest.attempts - 1)), 8)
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
        let chunk = background == nil ? self.chunk : max(self.chunk * 8, checkpoint.total / 96 + 1)
        while lanesInFlight.count < limit, var piece = pending.popLast() {
            if delayIfNeeded(piece, session: session) { continue }
            if piece.end - piece.start >= chunk {
                pending.append(piece.split(after: chunk))
            }
            let request = Resource.request(url, bytes: piece.start..<(piece.end + 1), etag: checkpoint.resource.etag)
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
            settle(checkpoint.total > 0 && checkpoint.written == checkpoint.total ? nil : RangeDownloadError.incomplete)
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
            if checkpoint.written > initialBytes { try save() }
            try handle.close()
            if let error { throw error }
            continuation.resume()
        } catch {
            try? handle.close()
            continuation.resume(throwing: error)
        }
    }
}
