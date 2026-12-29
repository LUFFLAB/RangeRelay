import Darwin
import Foundation
import RangeRelay

/// The Python fixture launches one process per attempt, including the resume.
@main
struct Probe {
    static func main() async {
        do {
            try await run()
        } catch {
            FileHandle.standardError.write(Data("Download failed: \(error)\n".utf8))
            exit(1)
        }
    }

    static func run() async throws {
        let args = CommandLine.arguments
        guard args.count == 4, let port = UInt16(args[1]), port != 0,
              ["normal", "backlog", "stall", "return", "hold", "pause", "cancel", "resume",
               "crash", "relaunch", "changed"].contains(args[2])
        else { throw URLError(.badURL) }

        let mode = args[2]
        if mode == "relaunch" {
            let first = RangeDownload.cancelAbandonedSessions()
            let second = RangeDownload.cancelAbandonedSessions()
            guard first == 1, second == 0 else {
                throw CheckFailed.unexpectedCancellationCounts(first, second)
            }
        }
        let route = ["hold": "pause", "cancel": "resume", "crash": "relaunch"][mode] ?? mode
        guard let source = URL(string: "http://127.0.0.1:\(port)/\(route)") else {
            throw URLError(.badURL)
        }
        let destination = URL(fileURLWithPath: args[3])
        let download = RangeDownload(from: source, to: destination)
        if ["normal", "backlog", "stall", "return", "hold", "crash"].contains(mode) {
            download.prepareForBackground()
        }

        let mib: Int64 = 1 << 20
        if mode == "hold" {
            // No range can finish, so only unfinished background bytes are at stake.
            Task {
                while (download.receivedFraction ?? 0) < 3.0 / 17 { try? await Task.sleep(for: .milliseconds(20)) }
                download.cancel()
            }
        }
        do {
            try await download.start { progress in
                if progress.savedBytes < progress.totalBytes,
                   FileManager.default.fileExists(atPath: destination.path) {
                    let message = "The destination appeared before the transfer finished.\n"
                    FileHandle.standardError.write(Data(message.utf8))
                    exit(1)
                }
                if mode == "backlog", [mib, 8 * mib].contains(progress.savedBytes) {
                    download.prepareForForeground()
                    // Hold the serial delegate beyond two stall checks while the server finishes.
                    Thread.sleep(forTimeInterval: 12)
                }
                if mode == "return", progress.savedBytes == 9 * mib {
                    download.prepareForForeground()
                }
                if mode == "crash", progress.savedBytes == 8 * mib {
                    // Progress follows the checkpoint write. Skip all normal session cleanup.
                    _exit(0)
                }
                if mode == "cancel", progress.savedBytes == mib {
                    download.cancel()
                }
            }
        } catch is CancellationError where mode == "cancel" || mode == "hold" {
            return
        } catch RangeDownloadError.sourceChanged where mode == "changed" {
            return
        }

        if ["hold", "cancel", "crash", "changed"].contains(mode) {
            throw CheckFailed.unexpectedSuccess
        }
    }

    enum CheckFailed: Error {
        case unexpectedSuccess
        case unexpectedCancellationCounts(Int, Int)
    }
}
