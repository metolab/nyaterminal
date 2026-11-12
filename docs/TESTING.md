# Testing

## Which tests to run

Run what can fail because of the change, and nothing that cannot. A suite that passed on the same tree is not run again.

| When | What | Time |
|---|---|---|
| While editing | `scripts/run-tests.sh --filter <suite or test>` for what is being worked on | seconds |
| Before each commit | `scripts/verify.sh`, which reads the change and runs only what it can affect (below) | 10 s to 3 min |
| A person would see the change | one Mac scenario: `NYA_UI_ONLY=<name> scripts/ui-test-mac.sh`, from the list `verify.sh` prints | the first run's setup and that scenario, not the 6 minutes of all |
| iOS-only UI, or an iOS UI test changed | that stage on one device: `NYA_UI_ONLY=<stage> scripts/ui-test-ios.sh`, or `--part core` | a stage, or 17 of the 39 minutes |
| Before a release, a change to the build, or a refactor across modules | `scripts/check.sh`, and for a UI change the full UI scripts (`docs/RELEASING.md`) | 3 min, UI 6 min to over an hour |

**`scripts/verify.sh`** compares the working tree with `HEAD` (`--base REF` for several commits, `--plan` to see the plan
and run nothing). From the paths that changed and the package's own graph (`scripts/verify-plan.py`):

- Only docs: nothing.
- Swift: lint, boundary rules and `swift build`. Then the test targets that depend, however far down, on a changed module, plus
  any changed test target. `LocalizationTests` for a catalog. All of them if every target is affected.
- `Package.swift`, `Package.resolved`, `Vendor/`, `Tests/Fixtures/` or the check scripts themselves: what `check.sh` runs.
- Transfers, `HostLink`, `LocalHostLink`, `SSHHostLink`, `SSHKit` changed: the two memory bounds, each alone.
- Sources, `Apps/` or `project.yml`: both Debug app builds, 15 s each when incremental.
- `project.yml`, `Apps/`, or app code whose changed lines mention `#if DEBUG`, `NYA_`, `DevelopmentFileSecretStore` or
  `LocalRunGuard`: the Release builds and the check that development code stays out of them.
- It never runs a UI suite. It names the Mac scenarios over the changed modules, for when a person would see the change.

**UI suites are for what a person sees or does.** A change to a model, a request or a rule is proven by its unit or E2E test, and a
background UI run would not show it anyway: the app is never active there. Pointer paths are the exception that always needs its
scenario, see `scripts/ui-test-mac.sh` below and the drag of build 5. The whole iOS run (39 minutes a device) and both devices at once
(`--all`) are for a release with UI changes, not for a commit.

## Commands

- `scripts/build-native.sh [--clean]`: native XCFrameworks. `scripts/check.sh` runs it if they are missing.
- `scripts/verify.sh [--base REF] [--plan]`: the part of `check.sh` a change can affect, see above. Before each commit.
- `scripts/check.sh [--no-apps]`: boundary self-test, lint, boundary rules, build, unit tests, both app
  targets in Debug and Release. Must pass before a release and after a change to the build.
- `scripts/run-tests.sh [swift test arguments]`: `swift test` under a watchdog. Use this, not bare `swift
  test`. Past the bound (15 minutes, 10 when filtered, or `NYA_TEST_BOUND` seconds) it writes a `sample` to
  `.build/check-logs/hang-*.txt`, kills the run's own process tree and exits 124.
- E2E tests are skipped unless `NYA_E2E_HOST` is set. See below. The exception is `LocalHerdrE2ETests`, which runs whenever
  a herdr binary exists at `NYA_HERDR` or `~/.local/bin/herdr`. Its servers are isolated, see "Real herdr" below.
- `scripts/soak.sh [minutes]`: several machines for a long time, see "Soak". Not part of `check.sh`.
- **`scripts/check.sh` does not disturb the person at the machine.** Windows that opening a surface needs are real but placed off every screen (`labOriginX` in `TerminalLab`), borderless and never key, and a test process has activation policy `.prohibited`, so no Dock icon and no focus change. `NYA_TERMINAL_ONSCREEN=1` brings them back for watching a run. Such a window has `animationBehavior = .none`: off screen its animation in or out never ends, and AppKit keeps a global queue thread waiting on each for good, so at the process's 70 (`kern.wq_max_constrained_threads`) nothing sent to a global queue runs again, a dial included, and every end-to-end test waits until the bound. Nothing moved out: the same suites run, with the same checks. `scripts/ui-test-ios.sh` opens the simulator. `scripts/ui-test-mac.sh` no longer takes focus: see below.
- `scripts/check.sh` fails if a test run leaves new `nya-*` names in `$TMPDIR` or `/tmp`.
- `LoginShellTests` (part of the full run) sends every command line the product makes through `/bin/sh`, bash, zsh, csh and tcsh, as
  sshd would with each as the login shell. Skipped for a shell this Mac does not have. See "Remote commands" in `docs/ARCHITECTURE.md`.
- **`scripts/ui-test-mac.sh` runs in the background.** The app never becomes active and has no Dock icon (`.accessory`), and its
  windows, Settings and Quick Look's panel included, are kept off every screen (`MacAutomationBackground`), so a person can go on
  working. An app that is not active has no key window, so the keys it posts are handed to the window by a local monitor, as
  `NSApplication` would: menus' key equivalents, the window's twice for a control key (libghostty's own replay), then the window.
  Presses and drags go through `NSWindow.sendEvent`, as a person's do: SwiftUI's gestures get nothing from a view's `mouseDown`
  called directly, which let build 5's drag in the sidebar pass a test and do nothing for a person, and kept the Files button
  shut. A window that is not key takes a first click for itself unless the view under it accepts one, so the view under each
  press is made to (`acceptsFirstMouse`, swapped on its class for the run), which is what a click in the key window gets. The app
  is still never made active: a probe that blocked every activation call found none asked for. AppKit's own table goes further,
  and takes a press in an app that is not active as the one that makes it active, selecting nothing: a press on the Files list
  (`pressInActiveApp`) has `NSApp.isActive` say true for the length of the press, as it is for a person working in the app.
  Quick Look's panel is never key in the background, so the keys a person's would send it are sent to it directly while it is up.
  `NYA_UI_FOREGROUND=1` runs it active and on screen, for watching a run.
- `scripts/ui-test-mac.sh [--screenshots]`: macOS end to end, about 6 minutes. The Debug app runs against a local
  fixture sshd through its real menus and models, and renders its own screenshots. Mouse events in the `terminal`
  scenario go through `NSWindow.sendEvent`, hit testing and gesture recognizers included, as a person's do: calling
  a view's `mouseDown` directly once let a broken click path pass. Each run starts the window at 1040 by 760, as
  macOS would otherwise restore whatever size an earlier run or a person left. No system automation, so no
  permission prompts. See `docs/DEFERRED.md` for what this cannot cover. The scenarios are in
  `Sources/AppComposition/DebugAutomation.swift`, compiled only into Debug.
- `scripts/ui-test-ios.sh [--screenshots] [--ipad] [--part core|polish]`, or `--all` for both devices at once: XCUITest on the
  simulator, pressing real controls against the fixture sshd. **A whole run on one device took 39 minutes** on the iPhone, of which the polish stages are about 21 (`--part polish`) and everything else about 17 (`--part core`), so run the part you need. With the `NYA_E2E_*` variables set it also reaches the remote host. Not part of
  `check.sh`, because it is slow. One build, then `test-without-building` for each stage. Logs and failure screenshots land in `.build/check-logs/ios-iphone/` or `ios-ipad/`, and each device has its own products, fixture and data. The terminal, files and walkthrough stages were run with both devices at once, and passed as they did alone. Each stage but the first starts on an empty server, and a fixture home with only its hidden files (`ui-fixture-sshd.sh herdr-fresh`), and each test in portrait, in the light.
- In the iOS tests, hosts and keys are reached through Settings (`openSettings`, `openHostSettings`, `openKeySettings`), machines are added
  from the main list's plus (`addMachine`, which tests and trusts in the form before saving), and Files opens with `files.toggle`.
  `showList` closes Settings and the Files sheet first. `reveal` counts a control as reachable only clear of the keyboard and the
  navigation bar, which XCUITest still calls hittable, and scrolls the files list for a file's row (`NyaiOSReveal.swift`). A control
  whose middle is above a bar's lower edge counts as hidden, unless it is the bar's own button; the list scrolled is the one holding
  the control, not the list behind a sheet; once the control has been seen, or with a keyboard up, it scrolls by short drags started
  beside the rows, because a swipe moves more than a landscape form shows and a press on a row can change it. `fillHost` presses
  Return after the user name, as the band between bar and keyboard on its side is too thin to stop the key row in.
- `scripts/ui-fixture-sshd.sh start|rekey|stop|fingerprint|herdr-link|herdr|herdr-stop DIR`: the fixture those two use.
  With no local herdr, both UI scripts say so and skip their workspace part. The Mac script ends with `walkthrough` (the product from an empty data directory, over SSH), `local` (the same on a Local machine, `NYA_UI_ONLY=local` for that alone) and a check that starting the app touches nothing outside its data directory, with `CFFIXED_USER_HOME` moving what the system calls home. `NYA_UI_FAST=1` stops the iOS script after the terminal stage, and `NYA_UI_ONLY=terminal` runs only the terminal scenario or stage after the first run, in either script.

## Rules for tests

- A hang must fail, not stall. Every suite has a `.timeLimit`, and the watchdog covers what a time limit
  cannot, such as a blocked thread. Never wait on a test run without a bound.
- Do not use Foundation `Process` in tests. `waitUntilExit` spins a run loop, and on a cooperative thread it
  was seen to wait forever for a process that was already killed. Use `BoundedProcess`.
- In-process servers use `ServerThreads`, which joins its threads. `shutdown` on a listening socket does not
  wake `accept` on Darwin.
- `sshd` tests start one `SshdFixture` per test, with `$HOME` set to the fixture's directory, so they never
  touch the real home. They are skipped if `/usr/sbin/sshd` is missing. Leak checks match threads by name,
  sockets by peer port, and a connection's wake pipe by its `Waker` being gone, which stays accurate with other
  tests running in parallel. Never count all of a process's descriptors: other suites open and close theirs
  meanwhile (53 to 126 was seen with nothing leaking). Pipes and sockets have no inode on macOS, so a descriptor
  number cannot be told from a reused one.
- **A fixture does not outlive its test process.** Each `sshd` runs in a process group of its own, watched by a
  small shell that ends that exact group when the test process is gone, and ends itself when the group is. One
  SIGPIPE crash once left 131 `sshd`s behind. Teardown ends the watchdogs first, by their exact PIDs.
- Writing to a child's standard input goes through a descriptor with `F_SETNOSIGPIPE`: a child that exits without
  reading must make the write fail, not kill the test process with SIGPIPE.
- **Never touch a descriptor number this code did not get.** Every suite runs in one process, so a number is someone else's a moment
  after it is closed. `dup2` onto a fixed number (77, in `noDescriptorIsInherited`) closed another test's socket or wake pipe, and was the
  cause of the full run's flaky connections; a high free number comes from `fcntl(fd, F_DUPFD, 200)`. A server's stop writes to its own
  pipe and shuts down its own clients only while it still owns them (`ServerThreads`, `Socks5TestServer`), and a class takes a
  descriptor only once its init can no longer fail, as its `deinit` would close it a second time.
- To find who closes what, `swiftpm-testing-helper` can run the test bundle with a small `DYLD_INSERT_LIBRARIES` library that
  interposes `close` and `close$NOCANCEL` and, on `EBADF`, prints the backtrace of that close and of the previous close of the same
  number. `swift test` and `bash` strip `DYLD_*`, so the helper is started directly with `env`, `DYLD_FRAMEWORK_PATH` set to the
  platform's `Developer/Library/Frameworks` and `DYLD_LIBRARY_PATH` to its `Developer/usr/lib`. Three full runs at once reproduce the
  old flakes within a few rounds.

## Debug builds and secrets

Debug builds keep secrets in an unencrypted file and never touch the Keychain. Never trigger a Keychain, password or
TCC prompt during development or tests. Anything skipped for that reason goes in `docs/DEFERRED.md`, with manual steps.

Environment read only by Debug builds, compiled out of Release, and checked by `scripts/check.sh`:

```
NYA_TEST_DATA_DIR         data directory for this run, so tests stay out of a developer's data
NYA_TEST_LOCAL_HOME       $HOME for a Local machine in an automated run. See "Local machine"
NYA_TEST_IMPORT_KEY_PATH  a private key to import on launch. Never printed. Used to bring the authorized
NYA_TEST_IMPORT_KEY_NAME  key into the simulator app for the remote host test
NYA_AUTOMATION, NYA_AUTOMATION_RESULT, NYA_AUTOMATION_SHOTS, NYA_FIXTURE_*   the macOS scenarios
NYA_TEST_FRAME_LOG        a file: the end of every frame each pane gets, escapes spelled out (`FrameLog`). For what the server
                          says about the cursor and modes. Start the app with `open -n --env NYA_TEST_FRAME_LOG=FILE`, not from a
                          shell inside herdr, whose `HERDR_*` must not reach a Local machine
```

**The accessibility audit** in the polish walks fails on anything not in `AuditAllowances` (`Tests/UITests/iOS/NyaiOSAuditAllowances.swift`),
where each entry names an element, by identifier, label or label pattern, and gives its reason. A finding with no element is named by its
screen. Nothing is ignored by category. A walk records every finding it does not allow and fails once at its end with all of them, so one
run shows them all. `NYA_UI_AUDIT_COLLECT=1` records without failing, for collecting what a changed screen reports, and every run writes
`audit-<device>.txt` beside the failure screenshots. `NYA_UI_POLISH_SHOTS=DIR` keeps a screenshot of each screen of each walk, which is
how the largest-type and contrast reasons were checked.

**Each polish walk is three tests, each a stage of its own**: `testP1Light` walks Settings, each of its pages and the forms,
`testP1LightHostKey` a host key decision, and `testP1LightWorkspace` a workspace, its terminal and the files; the same for P2 to
P5. A whole walk took 340 to over 480 seconds on an iPad with both simulators running, and 480 is a stage's bound, so the iPad's
Chinese and largest-type walks ran into it. Halved, the Settings half came to the bound again on an iPad alone once Settings had a
page for each thing (2026-11-04), so the host key decision is a stage of its own. The bound stays where it is.

Debug builds also publish what a terminal's screen says as an accessibility element, `terminal.text.<pane>`, with the status, grid and scroll offset as its label, for XCUITest. A Metal view has no text of its own. Compiled out of Release.

```
```

## iCloud

`CloudSyncTests` run two or three devices, each with its own catalog, secrets and `SyncCoordinator`, against one
`InMemoryCloudServer`, and sync them in an order a test chooses, as pushes would. They wait for what the coordinator takes in
from a local change by its stamp (`Device.stamped`), within a bound. A run with `NYA_TEST_DATA_DIR` never uses iCloud or the
key-value store, and an unsigned build cannot (`CloudGate`), so neither the check nor the UI scripts can reach an account.
What only a signed build with an account can show is in `docs/DEFERRED.md`, section 16.

## Remote test host

`ssh -o ProxyCommand=none lyn` reaches a Linux x86_64 host, logged in as root, with herdr 0.9.0 at
`/root/.local/bin/herdr` and `cursor-agent` at `/root/.local/bin/cursor-agent`. Get connection
details from `ssh -G -o ProxyCommand=none lyn`. It lists two identity files and only the second is
authorized, so pick the one that works. The identity file has no passphrase. Its herdr 0.9.0 has no
`remote-api-bridge` and no `terminal.mouse`; use a local `sshd` and a local herdr to test those.

The app's libssh2 path does not read SSH config. E2E tests take explicit settings:

```
NYA_E2E_HOST  NYA_E2E_PORT  NYA_E2E_USER  NYA_E2E_KEY_PATH
```

### Safety rules on `lyn`

This is a real machine and its default herdr session may hold real work.

- Use only the isolated session: `herdr --session nyatest ...`. App and tests set session `nyatest`.
- Never run `server stop`, attach with `--takeover`, send input, resize, or create or close anything
  in the default session. Reading `ping` from it is fine.
- Never install, upgrade or replace herdr.
- Do not edit `~/.ssh/authorized_keys` or sshd config on `lyn`. Test key installation against the
  local fixture `sshd`.
- Keep all test files under `/tmp/nyatest/`. Remove them, and stop the `nyatest` server, when done:
  `herdr --session nyatest server stop`.
- To test agent status, run `cursor-agent` in a `nyatest` pane. Only give it harmless prompts in a
  directory under `/tmp/nyatest/`.

- Running `cursor-agent` writes to `~/.cursor/projects/tmp-nyatest-*` and `~/.cursor/chats/<md5 of cwd>`.
  Remove those too, only for `/tmp/nyatest` paths.

`Tests/SSHKitTests/E2ETests.swift` runs when these are set. It uses only `/tmp/nyatest` and session `nyatest`,
which it starts with `herdr --session nyatest server` and stops afterwards.

The workspace scenario on `lyn` is `RemoteHerdrE2ETests`, about 30 seconds:

```
NYA_E2E_HOST=... NYA_E2E_USER=root NYA_E2E_KEY_PATH=~/.ssh/lynkey scripts/run-tests.sh --filter RemoteHerdrE2ETests
```

It refuses to run over a leftover session `nyatest`, starts and stops it, and compares the ids in the default session before and
after, with read-only calls. To lose the connection it kills the `sshd` session of its own runtime, `$PPID` of its own exec.

## Real herdr, locally

`HOME` in a fixture's sessions is the fixture's directory, so `herdr --session nyatest` there has its config, socket and shells
inside it. Each binary is a symlink to the real one. It never touches the real default session.

- **Running from inside a herdr pane is dangerous.** `HERDR_SOCKET_PATH` and friends are inherited, and without `--session`
  a `herdr` command goes to the real server. Always pass `--session`, and use `env -i`, as the fixtures do.
- Tests in the simulator cannot start processes. They write a request file to `NYA_FIXTURE_MAILBOX`, and the script runs that
  one `herdr --session nyatest ...` in the fixture.
- Killing `scripts/ui-test-ios.sh` from outside leaves its `xcodebuild` running on the simulator, and the next run then fails in
  odd ways, such as a test seeing what another test made. Check `pgrep -fl xcodebuild` first.
- The simulator occasionally fails to launch the test runner ("Simulator device failed to launch", "Failed to create a bundle
  instance"), which fails a stage with no test having run. It happened in 2 stages out of about 40. Run it again.
- **A simulator can stop rotating.** Device orientation changes and no window follows, in any app, Safari included. `requireLandscape` fails with "the window did not rotate". `xcrun simctl shutdown <udid>`, then `xcrun simctl bootstatus <udid> -b`. Seen on both devices, after hours of being booted.
- Run with `alarm` or killed from outside, the script's fixture can stay in `/tmp/nya-ui-*`. Remove that exact directory.
- To check a failed run left nothing: `ps -ax | grep -E "nya-(ui|sshd)-"`.

## Terminals

`Tests/SSHKitTests/TerminalE2ETests.swift` runs the real stack: SSH, herdr, and libghostty surfaces in real windows, with what is on screen read back through `readViewportText`. Real windows
need a logged-in session, not a permission, and no prompt is involved. The scenarios are in `TerminalE2EScenario.swift`, the same on both kinds of machine.

```
scripts/run-tests.sh --filter LocalTerminalE2ETests     # about a minute, runs in check.sh when a herdr binary exists
NYA_E2E_HOST=... NYA_E2E_USER=root NYA_E2E_KEY_PATH=~/.ssh/lynkey scripts/run-tests.sh --filter RemoteTerminalE2ETests
```

These suites put real windows on the screen while they run, for a moment each. Print lines tagged `[terminal-e2e]` carry the numbers: latency, frames in a flood, resizes in a drag. `NYA_TERMINAL_FRAME_DUMP=FILE` writes cursor-agent's raw frames to a file, for looking at colors, and `NYA_TERMINAL_SHOTS=DIR` writes what its surface draws, light and dark. htop runs where it is installed, so on `lyn` and not on this Mac.

**Safety, enforced.** `GuardedLink` wraps every link the lab uses. It refuses any `herdr` command line without `'--session' 'nyatest'` and any socket outside `/herdr/sessions/nyatest/`, and a refusal fails the test.
`confirmSafeToControl` checks before each pane is attached that the socket is the fixture's. The fixture's sessions have a clean environment from sshd, so `HERDR_*` from a pane this runs in do not reach them. The lyn suite
compares the default session's ids before and after, checks that the three processes that are not ours (`herdr server` 3903, `cursor-agent` 930658, `remote-client-bridge` 2297181) are alive at the end, and kills only the `sshd` of its own exec by `$PPID`.

## Files and pastes

`Tests/SSHKitTests/FilesE2ETests.swift`, with its scenarios in `FilesE2EScenario.swift`. Lines tagged `[files-e2e]` carry the numbers.

```
scripts/run-tests.sh --filter "FixtureFilesE2ETests|FixturePaneE2ETests"    # about 2 minutes, part of check.sh
NYA_E2E_HOST=... NYA_E2E_USER=root NYA_E2E_KEY_PATH=~/.ssh/lynkey scripts/run-tests.sh --filter LynFilesE2ETests    # about 5 minutes
```

**Safety, enforced.** `GuardedFileSystem` refuses any path outside its root (`/tmp/nyatest` on lyn), any relative path and any with `.` or `..`, before it reaches the server. `GuardedLink.fileSystem()` returns one, and `theGuardRefusesEverythingOutsideItsRoot` proves it. Nothing mutates from home on lyn. The suite refuses a leftover `/tmp/nyatest`, checks free space by printing it, removes everything it made, and compares the default session's ids and the three foreign PIDs.

**Killing a connection on lyn** finds the `sftp-server` that holds a file open under `/tmp/nyatest`, which only this test can be, requires exactly one, and sends `TERM` to its parent `sshd` by exact PID, refusing the three foreign PIDs. Terminal connections are cut by `$PPID` of their own exec.

**Permission denied on lyn** runs as root, whom mode bits do not stop, so it uses `chattr +i` on a file under `/tmp/nyatest`, which `tmpfs` there supports. The fixture is not root and covers read, directory and write.

**Settings on a Mac.** Scenario `settings` (`NYA_UI_ONLY=settings`) goes through every page of the Settings window, a machine's and a
key's page and back, and measures from the frames the controls report, as its glass does not render in a scripted screenshot: the
sidebar stays where it is and the window keeps its size whatever the page, the add controls under the lists are at their full size, and
About has the icon and the name. A toolbar item on the list pages alone, and a pushed page's back button, each once made the sidebar move, under
the `Settings` scene's preferences toolbar, which is why Settings is a `Window` of its own now.

**Files and pastes in the apps.** `scripts/ui-test-mac.sh` has scenarios `files` and `paste`, and `scripts/ui-test-ios.sh` has stages `files` and `paste`. `NYA_UI_ONLY=files` or `paste` runs that one after the first run's setup, in either script.

```
NYA_TEST_UPLOAD_FILE, NYA_TEST_DOWNLOAD_DIR   stand for what the two system pickers would return
NYA_TEST_PASTE_FILE                           stands for what the pasteboard holds, on iOS, which raises a notice when read
```

Debug only, like the others. The Mac scenario instead uses a private named pasteboard, and never the general one.

## Local machine

**A Local machine's defaults point at the person's real herdr server, and showing a pane attaches with `--takeover`.** So:

- Tests: `LocalFixture` makes a home under `/tmp/nya-local-*`, refuses anything else, and passes `inherited:` explicitly so that nothing of this process's environment, such as `HERDR_SOCKET_PATH` from a pane, reaches a child. Every link is in a `GuardedLink`. `serverPID()` finds that fixture's server by the `HOME` in its environment, and throws unless there is exactly one, so no test can signal anything else.
- The app: under `NYA_TEST_DATA_DIR`, which every automated run sets, `LocalRunGuard` gives a Local link only with session `nyatest` and `NYA_TEST_LOCAL_HOME` under `/tmp/nya-`. Otherwise it gets a link that refuses everything, and the first-run Local machine is not added. `scripts/check-boundaries.pl` refuses `LocalHostLink(` anywhere but `LocalMachine.swift`, and `test-boundaries.sh` plants it. Debug only, compiled out of Release.
- Never start a Debug app by hand under automation with a Local machine on the default session.

```
scripts/run-tests.sh --filter "LocalHostLinkTests|LocalLinkE2ETests|LocalFilesE2ETests|LocalLocatorTests"
```

## Memory

`check.sh` runs `LocalFilesMemoryTests` and `FixtureFilesMemoryTests`, 200 MB there and back with a bound of 64 MiB, each in a process of its own under `NYA_MEMORY_SOLO`. A footprint is the whole process's. `FixtureFilesE2ETests/bigFiles` still moves and checks the file in the full run, without the bound.

## Hardening

`Tests/SSHKitTests/HardeningE2ETests.swift`, with `FaultProxy` (a TCP relay that drops after N bytes, stalls with no bytes and no close, or drops what exists) and `HostileHerdrServer` (a real Unix socket that answers garbage, half a line, 64 MiB, the wrong id, nothing). Part of `check.sh`. Lines tagged `[hardening]` carry the numbers. Real SOCKS5 goes through `Socks5TestServer`, via the app's own `ConnectionProbe` and runtime. A password goes through `MiniSSHServer` with `execHome`, where an exec runs for real with `env -i` and that `HOME`. A real `sshd` cannot check a password without being root: see `docs/DEFERRED.md`.

### Reload and restart

`reloadAndRestartAfterAnUpdate` (`LocalTerminalE2ETests`) reloads a fixture machine, then restarts its server through the fleet with
`server live-handoff`. With `NYA_HERDR_UPDATE` naming a newer binary, the fixture's `herdr` is pointed at it first, which is the owner's case:

```
NYA_HERDR=<0.9.1 build>/herdr NYA_HERDR_UPDATE=~/.local/bin/herdr scripts/run-tests.sh --filter reloadAndRestartAfterAnUpdate
```

The `lyn` terminal suite does the same in `nyatest`, onto its own binary. The lab's link refuses a handoff for any other session.

`NYA_SSHD_LOG_DIR=DIR` keeps every fixture `sshd`'s log, named by its port, for finding out why a connection failed in a full run.

### Other herdr versions

Built from the tags in the reference clone into a scratch directory, with nothing installed, and run with `NYA_HERDR=<binary>`:

```
NYA_HERDR=/path/0.9.2/herdr scripts/run-tests.sh --filter "theWholeScenarioOnALocalServer|agentReportsArriveByEvent|terminalsSnapshotAndEvents|reconnectAfterAServerRestart|textAndPrograms|managementAndMouse"
```

## Soak

`NYA_SOAK_DUMPS=DIR` keeps `vmmap --summary` of up to two high footprints, and a `footprint by phase` line closes the run.

`scripts/soak.sh [minutes]`, `Tests/SSHKitTests/SoakTests.swift`, skipped unless `NYA_SOAK_MINUTES` is set. Two fixture sshds, a third that flaps (dropped and stalled 20 s in every 65) through a `FaultProxy`, an isolated Local machine, one that nothing listens on, and lyn with `NYA_E2E_*`. Each has a terminal echoing every 5 seconds and, once a minute, a workspace made and closed and a transfer there and back, 2 MiB, 64 KiB on lyn. Fixtures also print `seq 1 20000`. Once a minute a `[soak]` line gives footprint, threads, descriptors, control streams and processes below the fixtures' sshds, and the run fails if any grew past its allowance after minute 5. A count of Swift tasks is not available from outside the runtime, so threads and open streams stand for it.

On lyn it is gentle, and otherwise under the same rules as the other suites: only `nyatest` and `/tmp/nyatest`, refuses leftovers, compares the default session's ids and the three foreign PIDs, stops its server and removes what it made. It runs no `cursor-agent`.

## Spikes

The M0 go/no-go checks, in their own package. Set the `NYA_E2E_*` variables first.

```
cd Spikes && swift build
.build/debug/spike-ssh [proxy-host:port]            # direct, zlib, SOCKS5, bad key, dead proxy
.build/debug/spike-rpc [count]                      # streamlocal against bridge, needs nyatest running
NYA_SPIKE_OUT=DIR .build/debug/spike-control SCENARIO...
    # first input resize scroll takeover observer closed lifecycle flood split modes paste
    # attachinput controlinput maxsessions tuiclient tui snapshot, and shutdown, which stops nyatest
.build/debug/spike-ghostty basic out.png            # needs a window server
.build/debug/spike-ghostty replay DIR NAME [prefix] # NAME is vim, htop or cursor, recorded by `tui`
python3 sanitize-fixtures.py DIR ../Tests/Fixtures/herdr
./fixture-sshd.sh DIR PORT                          # loopback sshd with a throwaway key
```

To point a spike at a local herdr, set `NYA_HERDR` to its path and use the loopback `sshd`. The iOS half
of the libghostty spike is `Spikes/GhosttyIOS`: `xcodegen generate`, build for the simulator, then
`xcrun simctl launch --console-pty`. Screenshots are in `Spikes/evidence/`.

## Local rules

- Do not touch the user's running local herdr default session except `ping` and read-only calls.
  Test Local against a named session `nyatest`.
- Never print private key contents or passwords in logs or test output.
