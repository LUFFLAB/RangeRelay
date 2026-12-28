# RangeRelay

Resume large HTTP downloads on iOS and macOS. RangeRelay tracks which bytes reached disk, hands unfinished ranges to a background `URLSession`, and retries stalled ranges independently.

**Swift 6 · iOS 16+ · macOS 13+ · No external dependencies**

![A stalled 8 MiB range is retried in two 4 MiB requests. The remaining 9 MiB stay on disk.](Documentation/recovery.svg)

[Run the recovery demo](Examples/Recovery/) · [Try the iOS app](Examples/iOS/) · [How recovery works](Documentation/Recovery.md)

## Install

In Xcode, choose **File → Add Package Dependencies** and enter `https://github.com/LUFFLAB/RangeRelay.git`. Select the **RangeRelay** library.

For a Swift package, add the dependency and link the product from your target.

```swift
.package(url: "https://github.com/LUFFLAB/RangeRelay.git", .upToNextMinor(from: "0.2.2"))
```

```swift
.product(name: "RangeRelay", package: "RangeRelay")
```

## Download a file

The server must support byte ranges, a known length and a strong ETag. Use a stable URL and choose a new file inside an existing, writable directory.

```swift
import Foundation
import RangeRelay

func saveArchive(from source: URL, to destination: URL) async throws {
    let download = RangeDownload(from: source, to: destination)
    try await download.start { progress in
        print(progress.savedBytes, "of", progress.totalBytes)
    }
    // The complete file is now at destination.
}
```

RangeRelay writes to a private directory beside the destination. Publication is an exclusive rename. If another file appears at the destination, the download fails without replacing it.

### Pause and resume

Call `download.cancel()` or cancel the Swift task running `start()`. Wait for the attempt to finish before starting another. Cancellation preserves the saved ranges and throws `CancellationError` if it wins the race with publication.

Create a new `RangeDownload` with the same source and destination to resume, even after restarting the app. Each instance runs once. To explicitly discard an idle partial download, call `try RangeDownload.discardPartialDownload(at: destination)`.

### Hand off to iOS

Keep the active download alive in your app. Forward scene changes to the same instance.

```swift
switch phase {
case .background: download.prepareForBackground()
case .active: download.prepareForForeground()
default: break
}
```

Forward background session events from your app delegate with [handleEvents(forBackgroundURLSession:completionHandler:)](Examples/iOS/RangeRelayDemo/RangeRelayDemoApp.swift). It returns `false` for a session the instance does not own. Your app must route that event to the appropriate handler.

iOS schedules background transfers. While your app is suspended, its recovery timer and progress callbacks cannot run. When the app wakes, RangeRelay lets the system deliver completed files before checking for stalled requests again. RangeRelay resumes from disk on the next start and does not reattach to sessions from a previous process. Force-quitting stops background transfers.

## Use an existing checkpoint format

Starting in 0.2.0, apps that already manage their files and validators can implement [RangeTransferPlan](Sources/RangeRelay/RangeTransfer.swift). The built-in `RangeDownload` API keeps its existing strong ETag and stable URL requirements.

Probe the source first. Choose `.resumable` only when a stable identity lets the app verify every partial response. For a known length without a reliable identifier, use `.replay` and compare every overlap with the saved file. Use `.whole` for a single response with or without a known length. Only `.resumable` can move to a background session.

The plan supplies requests, validates responses, writes bytes and saves its own checkpoint. Keep its file open until `start` returns. Synchronize writes before recording ranges. The app handles conflicts, cleanup and final publication. Keep credentials out of checkpoints.

```swift
func resume(_ plan: some RangeTransferPlan, transfer: RangeTransfer) async throws {
    try await transfer.start(plan) { progress in
        print(progress.savedBytes, "of", progress.totalBytes)
    }
}
```

Use one `RangeTransfer` per attempt. Retain it to forward scene changes and session events, just as you would with `RangeDownload`. Progress reports count bytes saved to disk. A whole response with no known length supplies its final size to the plan at the end of the transfer.

## Try it locally

On a Mac with Swift 6 and Python 3.9 or later, run these commands from the checkout.

```sh
swift test
python3 Examples/Recovery/demo.py
```

The [loopback demo](Examples/Recovery/) serves 17 MiB of random data. It checks the exact ranges requested during a stall, foreground recovery and a restart, compares completed files byte for byte, and verifies that a changed ETag prevents publication.

For a slower 32 MiB transfer with pause and resume, open the [iPhone Simulator example](Examples/iOS/).

## RangeDownload limits and errors

- Use direct HTTP(S) GET URLs. Prefer HTTPS. `RangeDownload` supports nonempty, uncompressed representations with a consistent strong ETag on every `206` response. A server that ignores the probe or supplies only a weak validator produces `.unsupportedServer`.
- A change to the request URL, final redirect URL, ETag or size can invalidate the checkpoint. On `.sourceChanged`, decide whether to discard the old partial file and start again. A refreshed signed URL counts as a change.
- `.destinationExists` and `.destinationBusy` protect existing files and concurrent writers. For `.invalidCheckpoint`, discard the partial download before retrying. Underlying networking and filesystem errors can propagate directly.
- Each download manages one file. Your app controls queueing, network policy and the number of simultaneous files. Pass `allowsCellularAccess: false` to disallow cellular transfers.

## Contributing

Bug reports are most useful with the OS version, the failing HTTP status, and a small reproducible test. Remove credentials, private URLs and personal data before posting. For behavioral changes, include a unit test or a loopback scenario that reproduces the problem.

[MIT License](LICENSE) · LUFFLAB
