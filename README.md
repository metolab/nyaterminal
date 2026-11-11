# nyaterminal

A native iOS and macOS client for [herdr](https://github.com/herdrdev/herdr). One window, many machines, each running its own herdr
server, reached over SSH with libssh2. A Mac also has a Local machine, for the herdr on that Mac.

The design is in `docs/ARCHITECTURE.md`, how it is tested in `docs/TESTING.md`, how a build is released in `docs/RELEASING.md`, and
what a person still has to verify by hand in `docs/DEFERRED.md`.

## What you need

macOS with Xcode, `xcodegen`, `swiftlint` and `perl`. herdr is not needed to build. A herdr binary at `~/.local/bin/herdr` or `NYA_HERDR`
turns on the tests that use a real server, always in a throwaway home.

## Build and run

```
scripts/build-native.sh        # OpenSSL and libssh2 as XCFrameworks, once. scripts/check.sh does this if they are missing
xcodegen generate
open NyaTerminal.xcodeproj     # schemes NyaMac and NyaiOS
```

## Where things are

The main window is machines and their workspaces in the sidebar, the selected workspace's terminals under one toolbar line with its
tabs, and the selected machine's files in a panel beside them (⌥⌘F, a sheet on an iPhone). Machines are added from the File
menu (⌘N) or the plus in Settings on a Mac, and in Settings → Machines on iOS. How each machine is reached, the keys, and the terminal's preferences are in Settings (⌘, on a Mac, the gear at the top of the
list on iOS). On an iPhone a workspace opens straight at its terminal: the title's menu picks the tab and pane, and the "…" menu holds
files, splits and closing. See "Decisions from the UI restructure" in `docs/ARCHITECTURE.md`.

A path in a terminal, such as one Claude Code prints, opens in Files on that pane's machine: ⌘-click it on a Mac, or long-press it on
iOS for Show in Files. A file is selected in its folder and previewed at the line the path gave. One that is not there shows the
nearest folder that is, and says so. See "A path is a link to Files" in `docs/ARCHITECTURE.md`.

On iOS an input box sits under the terminal: what is written or dictated there is edited first and sent with Return by the arrow
button, or without it from the button's menu. The box's keyboard button types into the terminal directly; a tap on the terminal
brings no keyboard. The keyboard pushes the terminal up rather than resizing it. See "The input box (iOS)" in
`docs/ARCHITECTURE.md`.

Clicks reach programs in a terminal on herdr 0.9.2 and later. On an older server, or one that was started before herdr was updated,
the pane says so on the first click, and the machine's page shows "Mouse input: Unavailable". Restarting that server fixes it.

A Debug build keeps secrets in an **unencrypted** file under its own data directory and says so under the sidebar, so that development
never raises a system prompt. A Release build uses the Keychain, needs signing with a keychain access group, and cannot fall back. See
`docs/DEFERRED.md` before distributing one: signing and the Keychain path have not been run.

## Test

```
scripts/verify.sh              # before a commit: only what the change can affect, chosen from the diff
scripts/check.sh               # everything: lint, boundaries, build, unit and fixture tests, all app targets. Before a release
scripts/run-tests.sh [--filter X]   # the tests under a watchdog. Not bare `swift test`
scripts/ui-test-mac.sh         # the Mac app through its own menus and models, including walkthroughs. Opens windows
scripts/ui-test-ios.sh [--ipad]     # XCUITest on the simulator
scripts/soak.sh [minutes]      # several machines for a long time, watched for growth
```

Read the safety rules in `docs/TESTING.md` before pointing anything at a real machine or a real herdr.
