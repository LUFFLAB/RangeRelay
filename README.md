# RangeRelay

[![Swift](https://github.com/LUFFLAB/RangeRelay/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/LUFFLAB/RangeRelay/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/LUFFLAB/RangeRelay)](https://github.com/LUFFLAB/RangeRelay/releases)
[![License](https://img.shields.io/github/license/LUFFLAB/RangeRelay)](LICENSE)

Resume large HTTP downloads on iOS and macOS. RangeRelay tracks which bytes reached disk, hands unfinished ranges to a background `URLSession`, and retries stalled ranges independently.

**Swift 6 · iOS 16+ · macOS 13+ · No external dependencies**

![A range stalls after 2 of its 8 MiB. The missing 6 MiB are retried in two 3 MiB requests. The other 11 MiB stay on disk.](Documentation/recovery.svg)

[Run the recovery demo](Examples/Recovery/) · [Try the iOS app](Examples/iOS/) · [How recovery works](Documentation/Recovery.md)

## When to use it

`URLSession` can resume a single download task on its own. RangeRelay is for large files that are likely to be interrupted.

- A background request can stall partway. RangeRelay requests only the missing bytes again.
- A download can start in your app, continue in a background session and return without losing saved bytes.
- The file on the server can change between attempts. RangeRelay checks its URL, ETag and size before it adds bytes to a partial file.

Use `URLSession` directly for small files, or if your server has no byte ranges.

## Install

In Xcode, choose **File → Add Package Dependencies** and enter `https://github.com/LUFFLAB/RangeRelay.git`. Select the **RangeRelay** library.

For a Swift package, add the dependency and link the product from your target.

```swift
.package(url: "https://github.com/LUFFLAB/RangeRelay.git", .upToNextMinor(from: "0.4.0"))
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

Call `download.cancel()` or cancel the Swift task running `start()`. Wait for the attempt to finish before starting another. Cancellation preserves the saved ranges and throws `CancellationError` if it wins the race with publication. It also saves what unfinished background requests received, when [the system makes those bytes available](Documentation/Recovery.md#keep-unfinished-bytes).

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

iOS schedules background transfers. While your app is suspended, its recovery timer and progress callbacks cannot run. When the app wakes, RangeRelay lets the system deliver completed files before checking for stalled requests again.

### After the app exits

If the system ends the app while a background transfer is running, the old session can keep using bandwidth. Call this once at launch, even if the user has yet to resume a download.

```swift
RangeDownload.cancelAbandonedSessions()
```

The first `start` in a process also checks for abandoned sessions. Both `RangeDownload` and `RangeTransfer` expose the same cleanup method. Calling either one covers both APIs and returns the number of cancellation requests. Live sessions keep running.

Start a new attempt with the same source and destination to reuse saved ranges. Cleanup leaves checkpoints intact. It depends on session identifiers recorded in the app’s cache since 0.3.0. See [recovery after process exit](Documentation/Recovery.md#after-process-exit) for the limits.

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

Return a `recoveryKey` from the plan and call `RangeTransfer.recoverAbandonedSessions(plan:)` at launch to also keep [what the system received after the app exited](Documentation/Recovery.md#after-process-exit).

Use one `RangeTransfer` per attempt. If you supply a `backgroundIdentifier`, use a fresh, nonsecret value such as a UUID for every attempt. Retain it to forward scene changes and session events, just as you would with `RangeDownload`. Progress reports count bytes saved to disk. A whole response with no known length supplies its final size to the plan at the end of the transfer.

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

Read the [contribution guide](CONTRIBUTING.md) to report a bug, run the checks or open a pull request. Report security problems [privately](SECURITY.md). The [release notes](https://github.com/LUFFLAB/RangeRelay/releases) list what changed in each version and how to upgrade.

[MIT License](LICENSE) · LUFFLAB
