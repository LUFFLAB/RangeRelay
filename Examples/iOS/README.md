# RangeRelay for iOS

Download a 32 MiB sample file in an iPhone simulator. The app links to the Swift package in this checkout. You need Xcode 16 or later, an iOS 16 or later simulator, and Python 3 on your Mac.

From the repository root, start the local server and leave it running.

```sh
python3 Examples/Recovery/demo.py --serve
```

Open [RangeRelayDemo.xcodeproj](RangeRelayDemo.xcodeproj), choose the **RangeRelayDemo** scheme and an iPhone simulator, then run.

1. Tap **Download**. The ring shows the bytes saved to disk.
2. Once the ring moves, tap **Pause**, then **Resume**. The app creates a new download for the same URL and destination.
3. Return to the Home Screen for a few seconds, then reopen the app. The app forwards scene changes and background session events to the active download. iOS controls when background transfers run.
4. When the download finishes, the app owns `Documents/Sample.bin`. Tap **Remove File** to run the demo again.

The server listens on your Mac's loopback interface, which the simulator can reach. Each server restart generates a different file. If you paused before restarting the server, choose **Discard Partial File** after the app detects the change.

The demo keeps one live transfer in memory. After relaunching the app, tap **Download** to reuse any saved ranges. The app does not reconnect to a session from a previous process.
