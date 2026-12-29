import Foundation

/// How the service supports partial requests.
public enum RangeTransferMode: Sendable {
    /// The caller can validate a stable representation. Skip recorded intervals.
    case resumable
    /// Request every interval again. The store verifies overlaps before writing.
    case replay
    /// The server returns one full body, possibly without a known length.
    case whole
}

/// An advanced transport adapter for clients with an existing file format and
/// their own source validators. Use RangeDownload for normal HTTP downloads.
///
/// RangeRelay serializes calls to the plan. Keep these methods synchronous and
/// never call back into the transfer. Only the progress callback may control it.
public protocol RangeTransferPlan: Sendable {
    var mode: RangeTransferMode { get }
    var totalBytes: Int64? { get }
    /// Sorted nonempty intervals within the file. Adjacent intervals are allowed.
    var savedRanges: [Range<Int64>] { get }

    /// A nil range requests the entire body. Include service-specific headers here.
    func request(for bytes: Range<Int64>?) -> URLRequest
    /// Check source identity and exact boundaries. This can run more than once.
    func validate(_ response: HTTPURLResponse, for bytes: Range<Int64>?) throws
    /// Called once for each unexpected HTTP status, even if no retry is possible.
    func shouldRetry(statusCode: Int) -> Bool
    /// Set this only for services that terminate otherwise healthy partial responses.
    var resetsRetryCountOnProgress: Bool { get }
    /// Lets recoverAbandonedSessions find this store after the process exits. The system keeps
    /// the key with each background task, so leave credentials out of it.
    var recoveryKey: String? { get }

    /// Update savedRanges after a successful write. Reject inconsistent overlaps.
    mutating func write(_ data: Data, at offset: Int64) throws
    /// Persist resumable ranges. For a body of unknown length the final size is passed at EOF.
    mutating func save(totalBytes: Int64?, complete: Bool) throws
}

public extension RangeTransferPlan {
    func shouldRetry(statusCode: Int) -> Bool { false }
    var resetsRetryCountOnProgress: Bool { false }
    var recoveryKey: String? { nil }
}

/// Runs a preflighted transfer into a caller-owned store. One instance per attempt.
/// The caller retains ownership of the store and its file handle until start returns.
public final class RangeTransfer: Sendable {
    private let client: TransferClient

    /// Request cancellation of abandoned RangeDownload and RangeTransfer sessions at app launch.
    /// Returns the number of sessions submitted for cancellation. Live transfers and saved
    /// ranges are preserved. The first start in a process also performs this check.
    @discardableResult
    public static func cancelAbandonedSessions() -> Int {
        TransferClient.cancelAbandonedSessions()
    }

    /// Saves what the background sessions of an exited process received, then closes them.
    /// Await this at launch, before starting a transfer into one of the same stores.
    ///
    /// The closure reopens the store for a recoveryKey and the URL its request used. It runs once
    /// per range, one at a time. Return nil to discard the bytes. Each response must pass the plan's
    /// validate before write and save. Sessions without a key are cancelled, as in cancelAbandonedSessions.
    public static func recoverAbandonedSessions(
        plan: @escaping @Sendable (_ recoveryKey: String, _ source: URL) -> (any RangeTransferPlan)?
    ) async {
        await TransferClient.recoverAbandonedSessions(plan: plan)
    }

    /// Supply a new, nonsecret identifier per attempt when routing background events yourself.
    /// Background sessions store this identifier in the app's cache until close.
    /// onDeferredHandoff runs when a background request made before start takes effect.
    /// For a running transfer, prepareForBackground performs the handoff synchronously.
    public init(allowsCellularAccess: Bool = true, allowsExpensiveNetworkAccess: Bool = true,
                backgroundIdentifier: String? = nil, onDeferredHandoff: @escaping @Sendable () -> Void = {}) {
        client = TransferClient(allowsCellularAccess: allowsCellularAccess,
                                allowsExpensiveNetworkAccess: allowsExpensiveNetworkAccess,
                                backgroundIdentifier: backgroundIdentifier, onDeferredHandoff: onDeferredHandoff)
    }

    public func start(_ plan: some RangeTransferPlan,
                      progress: @escaping @Sendable (DownloadProgress) -> Void = { _ in }) async throws {
        try client.begin()
        defer { client.close() }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let fetch = try RangeFetch(plan: plan, onProgress: progress)
            try await client.perform(fetch)
        } onCancel: {
            client.cancel()
        }
    }

    public var hasBackgroundTransfer: Bool { client.hasBackgroundTransfer }
    public var receivedFraction: Double? { client.receivedFraction }
    public var hasSavedBytes: Bool { client.hasSavedBytes }
    public func cancel() { client.cancel() }
    public func prepareForBackground() { client.prepareForBackground() }
    public func prepareForForeground() { client.prepareForForeground() }

    @MainActor
    public func handleEvents(forBackgroundURLSession identifier: String,
                             completionHandler: @escaping () -> Void) -> Bool {
        client.handleEvents(identifier) { completionHandler() }
    }
}

/// The built-in plan keeps strict entity validation and private file publication.
struct FilePlan: RangeTransferPlan {
    let url: URL
    let destination: URL
    let handle: FileHandle
    var checkpoint: TransferCheckpoint

    var mode: RangeTransferMode { .resumable }
    var totalBytes: Int64? { checkpoint.total }
    var savedRanges: [Range<Int64>] { checkpoint.ranges }

    func request(for bytes: Range<Int64>?) -> URLRequest {
        guard let bytes else { preconditionFailure("FilePlan only requests byte ranges") }
        return Resource.request(url, bytes: bytes, etag: checkpoint.resource.etag)
    }

    func validate(_ response: HTTPURLResponse, for bytes: Range<Int64>?) throws {
        guard let bytes else { throw RangeDownloadError.invalidResponse }
        try checkpoint.resource.validate(response, for: url, bytes: bytes)
    }

    mutating func write(_ data: Data, at offset: Int64) throws {
        try checkpoint.store(data, at: offset, in: handle)
    }

    func save(totalBytes: Int64?, complete: Bool) throws {
        try handle.synchronize()
        try checkpoint.save(for: destination)
    }
}
