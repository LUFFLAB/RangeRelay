import RangeRelay
import SwiftUI

@main
struct RangeRelayDemoApp: App {
    @UIApplicationDelegateAdaptor(Transfer.self) private var transfer
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            DownloadView(transfer: transfer)
        }
        .onChange(of: phase) { phase in
            switch phase {
            case .background: transfer.download?.prepareForBackground()
            case .active: transfer.download?.prepareForForeground()
            default: break
            }
        }
    }
}

// Keep the single transfer alive independently of the view hierarchy.
@MainActor
final class Transfer: NSObject, UIApplicationDelegate, ObservableObject {
    enum State {
        case ready, downloading, pausing, paused, complete, failed, stale
    }

    let source = URL(string: "http://127.0.0.1:8765/slow")!
    let destination = URL.documentsDirectory.appending(path: "Sample.bin")
    private(set) var download: RangeDownload?

    @Published private(set) var state: State = .ready
    @Published private(set) var progress: DownloadProgress?
    @Published private(set) var errorMessage: String?

    override init() {
        super.init()
        RangeDownload.cancelAbandonedSessions()
        if FileManager.default.fileExists(atPath: destination.path) {
            state = .complete
        }
    }

    func start() {
        guard download == nil, state != .complete else { return }

        // A new instance can reuse the partial file at the same destination.
        let current = RangeDownload(from: source, to: destination)
        download = current
        errorMessage = nil
        state = .downloading
        Task {
            defer { download = nil }
            do {
                try await current.start { update in
                    Task { @MainActor in
                        guard self.download === current else { return }
                        self.progress = update
                    }
                }
                state = .complete
            } catch is CancellationError {
                state = .paused
            } catch RangeDownloadError.sourceChanged, RangeDownloadError.invalidCheckpoint {
                state = .stale
                errorMessage = "The partial file no longer matches the server’s copy."
            } catch {
                state = .failed
                errorMessage = error.localizedDescription
            }
        }
    }

    func pause() {
        // Wait for start() to return before enabling Resume.
        state = .pausing
        download?.cancel()
    }

    func removeFile() {
        do {
            if state == .stale {
                try RangeDownload.discardPartialDownload(at: destination)
            } else {
                try FileManager.default.removeItem(at: destination)
            }
            errorMessage = nil
            progress = nil
            state = .ready
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        if download?.handleEvents(
            forBackgroundURLSession: identifier,
            completionHandler: completionHandler
        ) != true {
            completionHandler()
        }
    }
}
