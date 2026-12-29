# How RangeRelay recovers a download

Suppose an offline map is 17 MiB. The first background request stops after 2 of its 8 MiB. The next two requests finish, leaving the last 9 MiB on disk. The file already has its final length because those writes started at offsets 8 MiB and 16 MiB. Measuring file size alone would make a partial map look complete.

![The first range stalls after 2 MiB while the last 9 MiB are saved. Recovery splits only the missing 6 MiB.](recovery.svg)

## Identify the file

[Resource](../Sources/RangeRelay/Resource.swift) probes the first byte with `Range: bytes=0-0`. A usable response has status 206, a complete length in `Content-Range` and a strong ETag. The checkpoint stores a fingerprint of the original and resolved URLs, the ETag and the file length. Two URLs can share an ETag, so a tag alone cannot identify the file.

Subsequent requests send `If-Match` with the original tag. A server honoring this condition can reject a changed resource before sending its body. The client checks each response's URL, tag, range, length and encoding. An ETag is a version identifier. If your application requires a trusted content digest, verify it separately.

## Record what reached disk

[TransferCheckpoint](../Sources/RangeRelay/TransferCheckpoint.swift) merges intervals as pieces arrive. In the example, the sole saved interval is `[8, 17)` MiB. The transfer synchronizes its file handle before saving an atomic JSON checkpoint. When the client starts again it requests the gaps between saved intervals.

`DownloadProgress.savedBytes` counts recorded bytes. `receivedFraction` is an optional estimate for background transfers. It can include unfinished system requests and fall after a retry. Keep UI updates on the main actor. Wait for `start()` to return before opening the destination.

## Switch sessions

The foreground client schedules up to six 1 MiB ranges at once. During a handoff, it cancels foreground requests and schedules the remaining intervals as background download tasks. A late callback from an old session cannot write to a new request with the same task number.

[RangeFetch](../Sources/RangeRelay/RangeFetch.swift) watches individual background tasks while the process can run. After five seconds without progress on a started response, an eligible range can be retried. The client first saves the 2 MiB that arrived. Large stalled pieces split in half, so the example retries `[2, 5)` and `[5, 8)` MiB. If the app returns and the whole transfer stays idle for five seconds, the client brings the missing ranges back to the foreground. The same gap then takes six 1 MiB requests.

A range can finish while its file is still waiting for the session delegate. RangeRelay waits for file delivery and any batch of background events to finish before retrying ranges or switching back to foreground requests. After a delayed wake or the end of a batch, it allows five seconds for progress to resume. Ordinary file deliveries preserve the retry deadlines of other ranges.

The OS chooses when background requests run. The five-second threshold applies to the running client's timer. It cannot guarantee a retry deadline while the app is suspended. See Apple's [background session lifecycle](https://developer.apple.com/documentation/foundation/urlsessionconfiguration/background%28withidentifier%3A%29).

## Keep unfinished bytes

A background download task writes to a temporary file and hands it over only when the whole range is done. Cancelling the task normally throws that file away. Before a pause, a retry or a switch to the foreground, RangeRelay cancels with `cancel(byProducingResumeData:)` and copies the received part into the checkpointed file. It does the same when a task fails with resume data. `start()` returns after those bytes are saved. If the delegate stays silent for two seconds, it gives up on them.

The system provides resume data only when the response has an ETag or `Last-Modified`. [PartialBody](../Sources/RangeRelay/PartialBody.swift) reads the temporary file named in that data instead of passing it to `downloadTask(withResumeData:)`, because resume data repeats the original URL and the next attempt may need a renewed one. Its keys are undocumented. When the format, the file or its length is unexpected, RangeRelay ignores it and requests the range again.

## After process exit

A suspended app can wake and deliver completed files to its live transfer. When the process exits, the transfer loses its in-memory plan and file handle. A new attempt can reuse only the intervals in the saved checkpoint.

Before starting a background session, [RangeRelay](../Sources/RangeRelay/BackgroundSessions.swift) records its identifier in the app’s cache. Each session holds a separate file lock. A normal close removes the record. Process exit releases the lock, so the next launch can find abandoned sessions while other transfers keep their locks.

Call `RangeDownload.cancelAbandonedSessions()` or `RangeTransfer.cancelAbandonedSessions()` at launch. The first transfer also runs this check. Cleanup asks the system to cancel each abandoned session and discards any pending responses. The return value counts cancellation requests. The system may still finish work in flight.

Apps that use `RangeTransfer` can keep those responses instead. Return a `recoveryKey` from the plan, then await `RangeTransfer.recoverAbandonedSessions(plan:)` at launch before starting another transfer. RangeRelay stores the key and byte range in each background task's description. At the next launch it cancels unfinished tasks with resume data, reopens the store through the closure and writes each response that passes the plan's `validate`. This includes ranges that finished while the app was gone. A session that stays silent for two seconds is cancelled. `RangeDownload` has no recovery key, so it still discards them.

Cleanup is best effort. Clearing the cache removes the identifiers. Sessions created before 0.3.0 have no records. If the client cannot create a record, including when an identifier is already in use, the transfer stays in the foreground. Use a fresh identifier for every attempt and keep credentials out of it.

## Reproduce the failure

Run [the local example](../Examples/Recovery/). It checks requests against the expected intervals regardless of completion order. The pause case cancels three unfinished background ranges after 3 MiB of the first arrived, then launches a process that must request only the other 14 MiB. A separate cancellation case saves the second MiB first, exits the client and launches a fresh process that must skip that interval. The relaunch case exits without closing the background session, checks that the next process requests cancellation once, and skips the saved interval from 8 to 16 MiB. The server compares each completed file with its original random payload.
