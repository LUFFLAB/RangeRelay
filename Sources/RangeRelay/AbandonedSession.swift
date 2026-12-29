import Foundation

/// Names the range of a background task for a later process that no longer has its plan.
struct RecoveryLabel: Codable, Equatable {
    let key: String
    let bytes: Range<Int64>

    init(key: String, bytes: Range<Int64>) {
        self.key = key
        self.bytes = bytes
    }

    init?(_ text: String?) {
        guard let text, let label = try? JSONDecoder().decode(Self.self, from: Data(text.utf8)),
              label.bytes.lowerBound >= 0, !label.bytes.isEmpty else { return nil }
        self = label
    }

    var text: String? {
        (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) }
    }
}

/// Collects what one background session received for a process that exited, then closes it.
/// The serial delegate queue guards all state after the session starts.
final class AbandonedSession: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    typealias PlanSource = @Sendable (_ recoveryKey: String, _ source: URL) -> (any RangeTransferPlan)?

    private static let idleLimit: Duration = .seconds(2)
    private let plan: PlanSource
    private let queue: OperationQueue
    private var continuation: CheckedContinuation<Void, Never>?
    private var lastEvent = ContinuousClock.now

    private init(queue: OperationQueue, plan: @escaping PlanSource) {
        self.queue = queue
        self.plan = plan
    }

    static func recover(_ identifier: String, on queue: OperationQueue, plan: @escaping PlanSource) async {
        let delegate = AbandonedSession(queue: queue, plan: plan)
        await withCheckedContinuation { continuation in
            delegate.continuation = continuation
            let session = URLSession(configuration: .background(withIdentifier: identifier),
                                     delegate: delegate, delegateQueue: queue)
            session.getAllTasks { tasks in
                for task in tasks { Self.stop(task) }
                session.finishTasksAndInvalidate()
            }
            delegate.watch(session, after: idleLimit)
        }
    }

    private static func stop(_ task: URLSessionTask) {
        guard let task = task as? URLSessionDownloadTask, let label = RecoveryLabel(task.taskDescription),
              task.countOfBytesReceived > 0 else { return task.cancel() }
        // A complete file is already on its way to the delegate.
        if task.countOfBytesReceived < label.bytes.upperBound - label.bytes.lowerBound {
            task.cancel(byProducingResumeData: { _ in })
        }
    }

    // Never let a silent session hold up the app's launch.
    private func watch(_ session: URLSession, after delay: Duration) {
        Task {
            try? await Task.sleep(for: delay)
            queue.addOperation { [self] in
                guard continuation != nil else { return }
                let remaining = Self.idleLimit - (ContinuousClock.now - lastEvent)
                guard remaining <= .zero else { return watch(session, after: remaining) }
                session.invalidateAndCancel()
                finish()
            }
        }
    }

    private func finish() {
        continuation?.resume()
        continuation = nil
    }

    private func keep(_ body: Data?, of task: URLSessionTask) {
        defer { lastEvent = .now }
        guard continuation != nil, let body, !body.isEmpty, let label = RecoveryLabel(task.taskDescription),
              Int64(body.count) <= label.bytes.upperBound - label.bytes.lowerBound,
              let source = task.originalRequest?.url,
              let response = task.response as? HTTPURLResponse, response.statusCode == 206,
              var plan = plan(label.key, source), plan.mode == .resumable else { return }
        do {
            try plan.validate(response, for: label.bytes)
            try plan.write(body, at: label.bytes.lowerBound)
            try plan.save(totalBytes: plan.totalBytes, complete: false)
        } catch {
            // The next attempt requests this range again.
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        keep(try? Data(contentsOf: location, options: .mappedIfSafe), of: downloadTask)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        keep(PartialBody.take(from: error), of: task)
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        finish()
    }
}
