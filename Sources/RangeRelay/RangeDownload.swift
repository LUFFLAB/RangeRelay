import Foundation

/// Downloads one HTTP resource into a new file. Use a new instance for each attempt.
///
/// Reusing the same URL and destination resumes saved ranges when the server still
/// returns the same representation. Call cancel() or cancel the enclosing Swift task
/// to pause. A complete file appears at the destination only when publication succeeds.
public final class RangeDownload: Sendable {
    private let url: URL
    private let destination: URL
    private let client: TransferClient

    /// Request cancellation of abandoned RangeDownload and RangeTransfer sessions at app launch.
    /// Returns the number of sessions submitted for cancellation. Live transfers and saved
    /// ranges are preserved. The first start in a process also performs this check.
    @discardableResult
    public static func cancelAbandonedSessions() -> Int {
        TransferClient.cancelAbandonedSessions()
    }

    /// The destination's parent directory must already exist. Existing files are never replaced.
    public init(from url: URL, to destination: URL, allowsCellularAccess: Bool = true) {
        self.url = url
        self.destination = destination
        self.client = TransferClient(allowsCellularAccess: allowsCellularAccess)
    }

    /// Starts the transfer and waits for the completed file.
    ///
    /// Progress runs on a background executor. Update UI on the main actor.
    /// A resumed download first reports the progress it recovered from disk.
    public func start(progress: @escaping @Sendable (DownloadProgress) -> Void = { _ in }) async throws {
        try client.begin()
        defer { client.close() }
        guard let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else {
            throw RangeDownloadError.invalidURL
        }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let storage = try DownloadStorage(destination: destination)
            let saved = try TransferCheckpoint.load(for: storage.file)
            let resource = try await client.inspect(url)
            if let saved {
                guard saved.resource == resource else { throw RangeDownloadError.sourceChanged }
                if saved.written > 0 {
                    progress(DownloadProgress(savedBytes: saved.written, totalBytes: resource.total))
                }
            }
            let checkpoint = saved ?? TransferCheckpoint(resource: resource)
            if checkpoint.written < resource.total {
                let handle = try DownloadStorage.openPayload(storage.file)
                do {
                    if checkpoint.ranges.isEmpty { try handle.truncate(atOffset: 0) }
                    let plan = FilePlan(url: url, destination: storage.file, handle: handle, checkpoint: checkpoint)
                    let fetch = try RangeFetch(plan: plan, saveEachPiece: true, onProgress: progress)
                    try await client.perform(fetch)
                    try handle.close()
                } catch {
                    try? handle.close()
                    if case RangeDownloadError.httpStatus(200) = error { throw RangeDownloadError.invalidResponse }
                    throw error
                }
            }
            try Task.checkCancellation()
            try client.publish(storage, expectedSize: resource.total)
        } onCancel: {
            client.cancel()
        }
    }

    /// Stops this attempt, preserving the saved ranges and any recoverable bytes of unfinished
    /// background requests. Await the attempt before starting another.
    public func cancel() { client.cancel() }

    /// Moves incomplete ranges to a system background URL session.
    /// Call when the app leaves the foreground. Calling before start() is supported.
    public func prepareForBackground() { client.prepareForBackground() }

    /// Keeps a healthy system transfer running and recovers stalled work in the foreground.
    public func prepareForForeground() { client.prepareForForeground() }

    /// An estimate that also includes matching background responses still in flight.
    /// This can fall after a retry. Use DownloadProgress for the saved position.
    public var receivedFraction: Double? { client.receivedFraction }

    /// Forwards an app delegate background-session event to this live attempt.
    /// Returns false when the identifier belongs to another session.
    @MainActor
    public func handleEvents(forBackgroundURLSession identifier: String,
                             completionHandler: @escaping () -> Void) -> Bool {
        client.handleEvents(identifier) { completionHandler() }
    }

    /// Deletes the partial file and saved ranges for an idle destination.
    /// An already published file is never removed.
    public static func discardPartialDownload(at destination: URL) throws {
        try DownloadStorage(destination: destination).discard()
    }
}
