# Recover a stalled download

Run the example from the repository root on macOS 13 or later with Swift 6 and Python 3.9 or newer.

```sh
python3 Examples/Recovery/demo.py
```

[demo.py](demo.py) builds the [Swift client](Sources/Recovery/Probe.swift) in a temporary directory. Each case serves 17 MiB of random bytes on `127.0.0.1`. The server checks the request ranges and the script compares each completed file byte for byte. A failed check exits with a nonzero status.

| Case | What happens | What the script checks |
| --- | --- | --- |
| Normal | A background session downloads three ranges of 8, 8 and 1 MiB. | Each range is requested once. |
| Backlog | The client returns to the foreground and holds its first progress callback for 12 seconds. | Files waiting for delivery are saved without another request. |
| Stall | The first range stalls after 1 KiB. The other 9 MiB reach disk. | Only the missing 8 MiB are requested again, in two 4 MiB ranges. |
| Return | During the same stall, the client calls `prepareForForeground()` after saving 9 MiB. | After the stall timeout, eight 1 MiB foreground requests fill the gap. |
| Resume | Only the second MiB can finish. The progress callback cancels the foreground download. A new process uses the same URL and destination. | The destination is absent after cancellation. The second process probes again and skips the saved MiB. |
| Relaunch | The process calls `_exit` after saving the background range `[8,16)` MiB. The next process calls `RangeDownload.cancelAbandonedSessions()` twice before resuming. | The calls return 1 then 0. The destination stays absent until the new process fills the gaps without requesting the saved range again. |
| Changed | The probe succeeds, then the server returns a different ETag on each data response. | The client receives `RangeDownloadError.sourceChanged` and no destination appears. |

The trace omits the one-byte probe. Ranges can arrive in any order. For example, `[4,8)` covers four MiB starting at offset 4 MiB. The 1 KiB received during a stall belongs to an unfinished background task and does not count as saved.

The relaunch case checks how many sessions the new process asks macOS to cancel. The system may still finish requests in flight. The script launches both processes itself and does not simulate iOS suspension or system relaunch.

## Try the iOS example

```sh
python3 Examples/Recovery/demo.py --serve
```

Keep the server running while using the [iOS example](../iOS/) in Simulator. It serves a 32 MiB file at `http://127.0.0.1:8765/slow` and paces each range so you have time to switch apps. Restarting the server generates new bytes and a new ETag. Press Control-C to stop it.
