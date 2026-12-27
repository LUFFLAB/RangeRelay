import Foundation

/// Progress recorded on disk. A failed request cannot inflate the number of bytes saved.
public struct DownloadProgress: Sendable, Equatable {
    public let savedBytes: Int64
    public let totalBytes: Int64

    /// A value between zero and one. Await start() before opening the finished file.
    public var fractionCompleted: Double { Double(savedBytes) / Double(totalBytes) }
}

/// Transport and filesystem failures can also surface as URLError or CocoaError.
public enum RangeDownloadError: Error, Equatable, Sendable {
    case invalidURL
    case invalidDestination
    case destinationExists
    case destinationBusy
    case alreadyStarted
    case unsupportedServer
    case httpStatus(Int)
    case invalidResponse
    case incomplete
    case invalidCheckpoint
    case sourceChanged
}

extension RangeDownloadError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .invalidURL: "Provide an HTTP or HTTPS URL."
        case .invalidDestination: "Choose a local file in an existing directory."
        case .destinationExists: "A file already exists at the destination."
        case .destinationBusy: "Another download is using this destination."
        case .alreadyStarted: "Create a new RangeDownload to resume."
        case .unsupportedServer: "The server must support byte ranges and return a strong ETag."
        case let .httpStatus(code): "The server returned HTTP \(code)."
        case .invalidResponse: "The response does not match the requested byte range."
        case .incomplete: "The transfer ended before all bytes were saved."
        case .invalidCheckpoint: "The saved ranges are inconsistent with the partial file."
        case .sourceChanged: "The URL or file version changed. Discard the partial download to restart."
        }
    }
}
