import Foundation

/// The lock guards session ownership and lifecycle transitions. Delegate callbacks
/// look up the current fetch under the lock, then release it before doing file I/O.
final class TransferClient: NSObject, URLSessionDataDelegate, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let allowsCellularAccess: Bool
    private let allowsExpensiveNetworkAccess: Bool
    private let backgroundIdentifier: String?
    private let onDeferredHandoff: @Sendable () -> Void
    private var completedInBackground = false
    private var savedBytesAtClose = false
    private let callbacks: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return queue
    }()

    private var started = false
    private var cancelled = false
    private var closed = false
    private var wantsBackground = false
    private var probeTask: Task<Resource, Error>?
    private var foreground: URLSession?
    private var background: URLSession?
    private var backgroundID: String?
    private var record: BackgroundSessions.Record?
    private var completion: (@MainActor @Sendable () -> Void)?
    private var fetch: RangeFetch?

    private static let initialCleanup: Void = { _ = cancelAbandonedSessions() }()

    static func cancelAbandonedSessions() -> Int {
        BackgroundSessions.shared.cancelAbandoned { identifier in
            URLSession(configuration: .background(withIdentifier: identifier),
                       delegate: AbandonedSessionDelegate(), delegateQueue: nil).invalidateAndCancel()
        }
    }

    static func recoverAbandonedSessions(plan: @escaping AbandonedSession.PlanSource) async {
        // One queue for every session, because two of them can hold ranges of the same store.
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let sessions = BackgroundSessions.shared.claimAbandoned()
        await withTaskGroup(of: Void.self) { group in
            for (identifier, _) in sessions {
                group.addTask { await AbandonedSession.recover(identifier, on: queue, plan: plan) }
            }
        }
        for (_, record) in sessions { record.remove() }
    }

    init(allowsCellularAccess: Bool, allowsExpensiveNetworkAccess: Bool = true,
         backgroundIdentifier: String? = nil, onDeferredHandoff: @escaping @Sendable () -> Void = {}) {
        self.allowsExpensiveNetworkAccess = allowsExpensiveNetworkAccess
        self.backgroundIdentifier = backgroundIdentifier
        self.onDeferredHandoff = onDeferredHandoff
        self.allowsCellularAccess = allowsCellularAccess
    }

    private func configuration(identifier: String? = nil) -> URLSessionConfiguration {
        let config = identifier.map { URLSessionConfiguration.background(withIdentifier: $0) } ?? .ephemeral
        config.isDiscretionary = false
        config.allowsCellularAccess = allowsCellularAccess
        config.allowsExpensiveNetworkAccess = allowsExpensiveNetworkAccess
        config.httpMaximumConnectionsPerHost = 6
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 6 * 60 * 60
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        return config
    }

    func begin() throws {
        _ = Self.initialCleanup
        try lock.withLock {
            guard !started else { throw RangeDownloadError.alreadyStarted }
            guard !cancelled else { throw CancellationError() }
            started = true
        }
    }

    func inspect(_ url: URL) async throws -> Resource {
        let task = try lock.withLock {
            guard !cancelled else { throw CancellationError() }
            let task = Task {
                let session = URLSession(configuration: configuration())
                defer { session.invalidateAndCancel() }
                let (bytes, response) = try await session.bytes(for: Resource.request(url, bytes: 0..<1))
                bytes.task.cancel()
                return try Resource.inspect(response, for: url)
            }
            probeTask = task
            return task
        }
        defer { lock.withLock { probeTask = nil } }
        do {
            return try await task.value
        } catch {
            if task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    func perform(_ transfer: RangeFetch) async throws {
        try await withCheckedThrowingContinuation { continuation in
            var handedOff = false
            lock.withLock {
                transfer.continuation = continuation
                guard !cancelled else { return transfer.cancel() }
                fetch = transfer
                let session = URLSession(configuration: configuration(), delegate: self, delegateQueue: callbacks)
                foreground = session
                if wantsBackground, transfer.supportsHandoff { handOff(transfer) }
                handedOff = transfer.isHandedOff
                if !handedOff { transfer.kick(session) }
            }
            if handedOff { onDeferredHandoff() }
        }
    }

    func publish(_ storage: DownloadStorage, expectedSize: Int64) throws {
        try lock.withLock {
            guard !cancelled else { throw CancellationError() }
            try storage.publish(expectedSize: expectedSize)
        }
    }

    func prepareForBackground() {
        lock.withLock {
            guard !closed, !cancelled else { return }
            wantsBackground = true
            if let fetch, fetch.supportsHandoff { handOff(fetch) }
        }
    }

    // Called under lock. No delegate-owning session is allocated before start().
    private func handOff(_ transfer: RangeFetch) {
        if background == nil {
            let id = backgroundIdentifier ?? ((Bundle.main.bundleIdentifier ?? "RangeRelay") + ".rangerelay." + UUID().uuidString)
            // Keep using the foreground session if we cannot safely own this identifier.
            guard let record = try? BackgroundSessions.shared.register(id) else { return }
            self.record = record
            backgroundID = id
            background = URLSession(configuration: configuration(identifier: id), delegate: self, delegateQueue: callbacks)
        }
        if let background { transfer.handOff(to: background) }
    }

    func prepareForForeground() {
        lock.withLock {
            guard !closed, !cancelled else { return }
            wantsBackground = false
            if let foreground { fetch?.prepareForForeground(foreground) }
        }
    }

    func handleEvents(_ identifier: String, completion: @escaping @MainActor @Sendable () -> Void) -> Bool {
        lock.withLock {
            guard !closed, backgroundID == identifier, self.completion == nil else { return false }
            fetch?.beginDelivery()
            self.completion = completion
            return true
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        // Once the last range has completed, close() releases the app only after
        // start() has also published the file or reported the failure.
        if current?.isSettled != true { finishBackgroundEvents() }
    }

    private func finishBackgroundEvents() {
        let handler = lock.withLock {
            if completion != nil { fetch?.endDelivery(batch: true) }
            defer { completion = nil }
            return completion
        }
        if let handler { DispatchQueue.main.async { handler() } }
    }

    func close() {
        let (sessions, record) = lock.withLock {
            closed = true
            completedInBackground = fetch?.isHandedOff == true
            savedBytesAtClose = fetch?.hasSavedBytes == true
            fetch = nil
            defer {
                foreground = nil
                background = nil
                self.record = nil
            }
            return ([foreground, background].compactMap { $0 }, self.record)
        }
        for session in sessions { session.invalidateAndCancel() }
        record?.remove()
        finishBackgroundEvents()
    }

    func cancel() {
        let (task, transfer) = lock.withLock {
            cancelled = true
            return (probeTask, fetch)
        }
        task?.cancel()
        transfer?.cancel()
    }

    private var current: RangeFetch? { lock.withLock { fetch } }
    var hasBackgroundTransfer: Bool {
        lock.withLock { !cancelled && (fetch?.isHandedOff ?? completedInBackground) }
    }
    var hasSavedBytes: Bool { lock.withLock { fetch?.hasSavedBytes ?? savedBytesAtClose } }
    var receivedFraction: Double? { current?.receivedFraction }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        let accepted = current?.accept(dataTask, response: response) == true
        completionHandler(accepted ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        current?.write(task: dataTask, data: data)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        current?.received(downloadTask, total: totalBytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let transfer = current else { return }
        transfer.beginDelivery()
        defer { transfer.endDelivery() }
        guard let response = downloadTask.response, transfer.accept(downloadTask, response: response) else { return }
        do {
            let data = try Data(contentsOf: location, options: .mappedIfSafe)
            transfer.write(task: downloadTask, data: data)
        } catch {
            transfer.failDownload(downloadTask, error: error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // Take the file even for a task that no longer matters, so it cannot pile up.
        let body = PartialBody.take(from: error)
        current?.finishedTask(task, error: error, body: body, session: session)
    }
}

/// A previous process's session may have completed files waiting for a delegate.
/// Only the checkpoint can tell the next attempt which bytes it can reuse.
private final class AbandonedSessionDelegate: NSObject, URLSessionDownloadDelegate {
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}
}
