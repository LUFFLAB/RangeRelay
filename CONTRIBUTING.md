# Contribute to RangeRelay

Bug reports, documentation fixes and code are all welcome. This guide covers what to include and which checks to run.

## Open an issue first

- **Bugs.** Use the [bug report form](https://github.com/LUFFLAB/RangeRelay/issues/new?template=bug_report.yml). A small program or test that reproduces the problem helps most.
- **Behavior changes.** Open an issue before you change the public API, the checkpoint format, retry timing or the switch to a background session. Typos and small fixes can go straight to a pull request.
- **Questions.** Open a blank issue.
- **Security problems.** Report them privately, as described in the [security policy](SECURITY.md).

Before you post a log, remove credentials, private URLs and personal data.

RangeRelay has no external dependencies, and each download manages one file. Queues, network policy and file management belong in the app, so expect a maintainer to decline a pull request that adds them.

## Set up

You need a Mac with Xcode 16 or later and Python 3.9 or later. Fork the repository, then clone your fork.

```sh
git clone https://github.com/<your-account>/RangeRelay.git
cd RangeRelay
swift build
```

## Run the checks

CI runs these three commands on every pull request. Run them locally first.

```sh
swift test
python3 Examples/Recovery/demo.py
xcodebuild -project Examples/iOS/RangeRelayDemo.xcodeproj \
  -scheme RangeRelayDemo -destination 'generic/platform=iOS Simulator' \
  CODE_SIGNING_ALLOWED=NO build
```

[demo.py](Examples/Recovery/) starts a server on your Mac, interrupts downloads in several ways and compares each finished file byte for byte.

CI builds with an older Swift 6 compiler than the latest Xcode. If a change compiles on your Mac and fails there, look for a type that the older compiler cannot infer.

## Write the change

- Add a test that fails without your change. Unit tests go in [Tests/RangeRelayTests](Tests/RangeRelayTests/). If the behavior depends on real requests, add a case to `demo.py`.
- Name a test after the behavior it checks, such as `testRejectsMalformedSavedRanges`.
- Keep checkpoints from earlier releases readable. People resume downloads after they update an app.
- Add a `///` comment to new public API. Say what the caller must do and what can fail.
- Indent with four spaces and keep lines within 120 columns. Leave lines you did not need to change as they are.
- If the behavior changes, update the [README](README.md) or [How RangeRelay recovers a download](Documentation/Recovery.md) in the same pull request.

## Name branches and commits

Start both with one of these types: `feat`, `fix`, `docs`, `refactor`, `test`, `perf`, `build`, `ci`, `chore` or `revert`.

| | Format | Example |
| --- | --- | --- |
| Branch | `type/short-description` | `fix/background-event-drain` |
| Commit | `type: what the commit does` | `fix: wait for background file delivery before retrying stalled ranges` |

## Open a pull request

1. Keep the pull request to one change.
2. Fill in the template. List the checks you ran and anything you could not check, such as behavior on a real device.
3. Wait for CI. If this is your first contribution, a maintainer has to approve the run.

A maintainer reviews and merges the pull request. Your contribution is released under the [MIT License](LICENSE).

By taking part, you agree to follow the [code of conduct](CODE_OF_CONDUCT.md).

## Publish a release

This section is for maintainers. Before 1.0, raise the minor version for a breaking change, because the README tells apps to install with `.upToNextMinor`.

1. Update the version in the README install example and merge it.
2. Create a GitHub release from `main`. Use the bare version as the tag, such as `0.4.0`, and `RangeRelay 0.4.0` as the title.
3. Say what changed for the app, then add an **Upgrading** section that covers existing checkpoints and transfer plans.

Published tags cannot be moved or deleted, because Swift Package Manager records the commit behind each version. Fix a bad release with a new patch version.
