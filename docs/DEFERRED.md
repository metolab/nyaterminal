# Deferred system-security checks

By decision of the project owner, nothing that would make a person type a password or approve a system
prompt may block development. Everything skipped for that reason is listed here, with the exact steps
to verify it by hand at the end. Add to this list whenever something new is skipped.

SSH host key verification, key parsing and other in-app security logic need no system prompt. They are
not deferred, and stay on and tested.

## The development secrets backend

**Debug builds keep every secret (private keys, passwords, known hosts) in a plain, unencrypted JSON file**:
`<data directory>/development-secrets.json`, mode 0600, directory 0700. The class is
`DevelopmentFileSecretStore` in `Sources/Vault`. It needs no signature and raises no prompt.

- Selected at compile time in `Sources/AppComposition/SecretsBackend.swift`. There is no runtime choice.
- Debug builds use their own data directory (`nyaterminal-development`), and show a label in the sidebar
  saying that secrets are in an unencrypted file.
- Release builds use `KeychainSecretStore` with `.dataProtection`. They cannot fall back: the class does
  not exist in Release, `scripts/check-boundaries.pl` refuses any mention outside `#if DEBUG`, and
  `scripts/check.sh` searches the Release binaries for it, with the Debug binary as a control.

## 1. The Keychain backend in the app

The code is in place (`KeychainSecretStore`), and has never run inside the app.

Needs an Apple Development identity and a keychain access group entitlement on both platforms.

1. `keychain-access-groups` is in both apps' entitlements (`project.yml`), signed automatically with the owner's team.
   Build once from Xcode, or with `-allowProvisioningUpdates`, so the profiles are made.
2. Build Release, install, launch.
3. Generate a key, add a host with a password, accept its host key.
4. Quit and relaunch: the key, host and trusted key are all there, with no prompt.
5. Rebuild and install over it: the same, with no prompt.
6. In Keychain Access or with `security find-generic-password -s moe.lyn.nyaterminal.secrets`, confirm that items
   are present, marked this-device-only, and not in iCloud.
7. Delete the host and key in the app: their items are gone.
8. iOS device: repeat 2 to 5, then lock the device and confirm a read fails with `.locked`, and the app says so.

### What a Release build does until then

An unsigned Release build should fail with `SecretStoreError.missingEntitlement` on its first write and show that
error. This is deliberate, and is not a bug to work around. Release builds compile and are checked for the absence
of development code, but **no Release build has been run**, so this behavior is expected and not observed.

### Measured before this was deferred

From a throwaway probe on macOS 26.6, run with `kSecUseAuthenticationUIFail` so that no prompt appeared, and
its items deleted afterwards. These are notes for whoever picks this up, not a tested design.

| Build | Result |
| --- | --- |
| Data protection, ad hoc, no entitlement | read `-25300` (looks like "not found"), write `-34018`. So only a write can detect this. |
| Data protection, ad hoc, `keychain-access-groups` entitlement | killed at launch (exit 137) |
| File keychain, default ACL, same binary | works across relaunches |
| File keychain, default ACL, any other cdhash | read `-128` without UI, so a password prompt with UI. Delete `-25244`. Every rebuild would prompt. |
| iOS simulator, data protection, ad hoc or linker signed | `-34018` |

One earlier probe run read a default-ACL item from a rebuilt ad hoc binary successfully. It did not repeat in the
controlled run behind this table, and the cause is unknown, so recheck this row before relying on it.

## 2. macOS control-level UI automation

XCUITest and System Events on macOS need Accessibility or automation permission (TCC). So `scripts/ui-test-mac.sh`
runs the app against the same real models, real menus and a real sshd, but does not press controls in the
window. The same SwiftUI views are pressed by the iOS XCUITest, not on the Mac.

To verify: grant permission, add a macOS UI test target, and port `Tests/UITests/iOS/NyaiOSUITests.swift`.
Or by hand, in a Debug build:

1. Hosts plus button, fill in the form, Save. Sidebar row appears and is selected.
2. Keys plus button, Generate, Import from a file and from pasted text with a passphrase.
3. Test Connection, Trust, Replace Key after toggling the acknowledgement.
4. Right-click a row: Edit, Test, Delete. Each shortcut: Cmd-N, Cmd-Option-N, Cmd-Shift-I, Cmd-Option-T, Cmd-E, Cmd-Delete.
5. Turn on VoiceOver and walk through the same screens. Check that nothing is unlabelled.

### The workspace UI on the Mac (M2)

The `workspace` scenario drives the same models and real menus against real herdr. These were not pressed on a Mac, and the
key equivalents were not typed, only their menu items invoked. The same views are pressed on iOS. To verify, in a Debug build
with two hosts and a third that cannot be reached:

1. Sidebar: agents, machines with workspaces, the chevron, right-click on a machine and a workspace. Drag a workspace to reorder.
2. Workspace: tab strip, plus button, right-click a tab, click a pane, the split and close buttons in a pane's header, the ellipsis menu.
3. Each key in the table in docs/ARCHITECTURE.md, with focus in the sidebar and in the detail.
4. ⌘K: type, arrows, Return, Escape. `onKeyPress` was never exercised by automation, on either platform.
5. With VoiceOver: machine rows, the chevron's own name, panes.
6. Sleep the Mac with a machine in backoff and wake it: it retries at once. Not run: it needs a real sleep. Turn the network off and on
   likewise: `NWPathMonitor` raises no prompt, but recovery was not exercised.

### Terminals on the Mac (M3)

The `terminal` scenario sends real key and mouse events through `NSApp.sendEvent` inside the process, which needs no permission, and reads back what the surface shows. Not done, because each needs a person or a prompt:

1. **The clipboard.** Reading the general pasteboard from automation may raise a pasteboard prompt on recent macOS (not probed, as probes are not allowed either), and writing replaces what the owner has copied, so a scripted run does neither. By hand: select text with the mouse, ⌘C, paste elsewhere. Copy text elsewhere,
   ⌘V in a shell and in `vim` with `:set paste` off: multi-line text must land as one paste, not run line by line. The seam is tested at the wire, and the iOS simulator's Copy writes its pasteboard.
2. **A real input method.** The scenario calls the view's `setMarkedText` and `insertText` as an input method would. By hand: pick Pinyin, type `nihao`, see the marked text at the cursor, choose 你好, and check that only that was sent. Then escape from a composition.
3. **Right Option.** The left one was sent as a real event. By hand: right Option-e then e types `é`, left Option-b moves back a word in a shell. Then each setting in Settings.
4. **Dragging the window's real edge** for the size of a live resize. `setContentSize` was used.
5. **Hover on a link, and a plain URL.** An OSC 8 link ⌘-clicked was run through the window, and a `file:` one and a path written out
   opened in Files, never the system. By hand: move a real mouse over a plain URL and over a path Claude Code printed, with ⌘ held, see
   each underlined, click it. In a narrow window, a long path that wrapped is a link only up to the wrap.
6. **Selection by dragging.** The press and release were sent, not a drag. Also Shift-drag in `vim` with `:set mouse=a`.
7. **Copy on select** (Settings, Terminal, 2026-11-05), for the same reason as 1: libghostty writes the general pasteboard
   itself. By hand: with it off, drag over text and ⌘V elsewhere: what was copied before. Turn it on, with a terminal open: drag
   over text, ⌘V elsewhere: the selection, with no ⌘C. A double-click's word too. Turn it off again: a drag leaves the clipboard
   alone. On a second Mac on the same iCloud account, the switch follows.

### Terminals on iOS (M3)

1. **A real device**, and a software keyboard with a real input method. The simulator's `typeText` commits whole strings.
2. **Long-press Open Link and Show in Files** were not pressed. On an iPhone, Show in Files presents the files sheet and then, for text,
   the preview sheet over it as soon as the folder is listed; that order of presentations has not been seen on a device or a simulator. **An OSC 8 link whose text is not a URL cannot be opened on iOS at all**, since nothing hovers and the long-press looks at text only. Later: send libghostty a ⌘-click at that cell from the menu.
3. **A pinch** for the font size.
4. **A real background with the network cut**: pressing Home was tested. Leave it long enough for iOS to suspend the app, then come back.

### The input box on iOS (2026-11-09)

`testT8InputBoxSendsAndRuns` types into the box with `typeText`, which commits whole strings, and sends a line and two lines to a
shell. By hand, on a device:

1. **Dictation.** The system's and a third-party keyboard's voice input (WeChat, Doubao), a long passage with a correction in it:
   it lands in the box, can be edited, and nothing reaches the terminal before Send.
2. **Pinyin.** Type `nihao` and pick 你好: the placeholder never shows over the composition, and only 你好 is sent.
3. **Claude Code and Codex over herdr.** A one-line prompt, a `/compact`, a `!ls`, and a long prompt of several lines, each sent
   with Send: each is submitted once, and nothing is left in the agent's input. If a Return is taken as a line break, raise
   `composeReturnDelay` (200 ms) and say so in "The input box (iOS)".
4. **A hardware keyboard on an iPad.** ⌘↩ sends, Return makes a new line, ⇧⌘E goes from the box to the terminal and back. The box
   stays under the panes while the terminal has the keyboard.
5. **Pulling the box up** for a long text and down again, on a phone in portrait and landscape.
6. **A tap on the terminal** on a phone with no keyboard attached: no keyboard comes up, a click still reaches a program that
   tracks the mouse, and a keyboard that is up, the box's or the terminal's, goes. With a hardware keyboard on an iPad a tap still
   gives the terminal the keys.
7. **The keyboard pushes the terminal up, and does not resize it** (2026-11-10). `testT10KeyboardKeepsTheTerminalsSize` has the
   box's row of keys and the terminal's bar take the room, as the simulator shows no software keyboard. On a phone with none
   attached, with Claude Code or Codex running: tap the box, type a few lines, switch to the terminal with ⌨ and back, send, and
   tap the terminal. The agent never redraws for a new size, its input line stays in sight just above the box or the bar, and
   the terminal takes its room back once the keyboard is all the way down. Also the emoji and Pinyin keyboards, which are
   taller, the box pulled up, and an iPad's docked and floating keyboards.

## 3. Real macOS screenshots

`screencapture` needs Screen Recording permission (TCC). The Mac screenshots in `docs/screenshots/` (written by `--screenshots` runs, not committed) are rendered
inside the app with `cacheDisplay`, plus libghostty's surfaces read from their `IOSurface`, which is in-process and asks nothing. `cacheDisplay` cannot draw backdrop materials: **the glass sidebar comes out blank
and glass toolbar buttons come out as blocks, in the images only**. A view dump showed the sidebar's rows
present, but **how the Mac sidebar looks has never been seen**, including its match with herdrm's style.

To verify: run a Debug build, and look at or `screencapture` the window in light and dark, with some hosts and keys.
Check rows, selection, section headers, the plus buttons and the development label.

### The sidebar and Files after the November changes

Not seen, for the reason above: the main window's sidebar and detail come out blank in `cacheDisplay` and in a layer render. Measured
instead: where a selected row's selection is drawn (10 points in, corners of 8, full height), which the hover now copies. By hand, in a
Debug build: hover a machine, a workspace and an agent, then click each, and check that the hover and the selection are the same shape
in the same place, at both levels of the outline. In the sidebar: press a workspace, and the row turns grey once, with no blue first; drag the sidebar's edge; hide it and bring it back
with its button and ⌃⌘S, the tabs staying. Open and close Files on a Local machine with a long terminal on screen. In Files: click a row (it selects), Space (Quick Look), arrow keys (it follows),
Escape, double click a folder, sort by each column, and show Kind from the header's menu. In the background run Quick Look's panel is
clear, and counts as closed once it shows nothing, since a panel that is not drawn never finishes closing: `NYA_UI_FOREGROUND=1` checks
it really goes.

### Files as the Finder's list (Build 21)

The Files list on a Mac is AppKit's own table (`FileTableView`), Quick Look's controller through the responder chain. A background
run has no key window, so the panel never becomes key there and finds no controller: the run gives it its data directly, and sends
the keys a person's would send to the panel straight to it. What only the front shows, by hand in a Debug build:

1. Click a file, Space: the panel zooms out of the row's icon and is key (the Files selection turns grey). ↓ and ↑ move through the
   list with it up, a folder shown as its icon, and Space closes it back into the icon. `log stream --predicate 'process == "Nya
   Terminal"' | grep "no controller"` stays silent throughout.
2. With the panel up, click the terminal: the panel closes. Click another file in the list instead: it shows that file.
3. Return on a file: its name becomes a field with the part before the extension selected. Type, Return: renamed, still selected, the
   list still has the keyboard. Escape instead: unchanged. A name with `/`: a beep, and the field stays.
4. ⌘↓ on a folder opens it, ⌘↑ comes back with it selected, ⌘⌫ asks to delete (the menu bar's Delete, and the list's own key, whichever
   AppKit gives it to first). Typing the start of a name selects it.
5. Drag a file and a folder to the Desktop: both arrive whole. Right click a row outside the selection: the menu acts on that row.
6. Hide a column from the header's menu, widen another, quit and relaunch: the table is as it was left.
7. Move the pointer along the path bar: each item lights under it, darkens while pressed, and nothing stays lit once it leaves. A
   long path keeps the folder shown whole at the end, the rest behind the leading •••, whose menu goes to any of them. Right click
   the list's empty part: New Folder, Upload, Sort By, Show Hidden Files, If a File Exists, as the panel's old … menu had.

## 4. macOS Local Network permission

The Mac scenarios connect only to loopback, which needs no permission. Connecting a Mac build to a machine on the
local network can raise the Local Network prompt. To verify: add a host on your LAN in a Debug build and test
it. Expect one prompt, with the text from `NSLocalNetworkUsageDescription`, then success.

## 5. Agent notifications on the Mac (November 24)

Unit tests cover what is told and when (`FeatureNotificationsTests`). Scripted runs post to `SilentNoticePoster`, so the system's
center, its prompt, a banner and opening one were not run. In a signed Debug build, on a machine with an agent:

1. Settings › Notifications says Not asked yet. Leave it, and give an agent in a tab you are not looking at a task. When it
   finishes, expect the system's prompt once; allow it, and the banner shows: "claude finished", "machine · workspace", the task.
2. With the app in front on another tab, an agent asking for permission shows a banner at once. Answer it in the pane: the
   notification leaves Notification Center.
3. An agent in the tab you are looking at, with the app in front: no banner.
4. Click a banner with the app behind another: the app comes to the front at that pane. Again with the main window closed: it
   opens there.
5. Turn notifications off in System Settings: Settings › Notifications says Off, with Open System Settings… going to the app's page.

## 6. The clipboard with files and images (M4)

Real pasteboards were not touched. On the Mac a private named pasteboard stood in for the general one, and on iOS a Debug variable stood in for reading it. So these need a person, in a Debug build:

1. Mac: copy a file in the Finder, ⌘V in a shell: its remote path, quoted, and the file on the machine under `~/.cache/nyaterminal/paste`.
2. Mac: take a screenshot to the clipboard (⌃⇧⌘4), ⌘V. Whether macOS raises its pasteboard privacy notice is not known, as probing is not allowed.
3. Copy two lines of text, ⌘V: one paste, at once, with no question.
4. iOS: the bar's paste button with a photo copied. iOS shows its own Allow Paste notice. Say what it does on Don't Allow: expected is that nothing happens.

## 7. The system pickers and drag and drop (M4)

`fileImporter` and a real drag cannot be driven without a prompt or a person.

1. Upload from a picker, a file and a folder, on both platforms, including one outside the app's container on iOS.
2. Mac: Download, choose a folder, and check the file lands, including `~/Downloads`, which may raise a TCC prompt the first time it is chosen.
3. Mac: drag a file from the Finder onto the list, and drag a row out to the Finder. **Neither `dropDestination` nor `FileDragOut` was ever run.**
4. iOS: share a finished download. Open the app's folder in the Files app.
5. A context menu on a row, on both platforms. iOS's was seen to open, and the UI test uses swipes.

## 8. Other things not run because they would prompt

- The file picker on import (`fileImporter`) was not opened by automation. Import from a file is tested at the
  model level. Pick a real file by hand on both platforms, including one outside the app's container on iOS.

## 9. The Local machine (M5)

Everything below the UI is tested on a real herdr, in an isolated home with session `nyatest`, and the app was run that way through its own models (`scripts/ui-test-mac.sh`, scenario `local`). **It has never been run against a real default session, on purpose**, and no automated run may. So, by hand, in a Debug build started from the Dock or Finder, not from a shell:

1. First launch with no data directory: "This Mac" is in the list, and online if your herdr runs. Nothing on the server changes until a tab is chosen: a TUI attached to it then goes to that tab and its workspace (see "Selecting is local, but for tabs" in `docs/ARCHITECTURE.md`).
2. Delete it, quit, relaunch: it stays deleted. Add it again from the host form's Machine picker. The picker is not on iOS.
3. Open a pane: this attaches with `--takeover`, as any pane does. If a herdr TUI holds that pane, see what it does. Type, resize, split.
4. Quit the app with panes open: the server and its panes stay. `ps` shows no leftover `herdr terminal session control` from the app.
5. Stop the server from a shell: the machine says the server is not running, and Start Server brings it back. Quit the app afterwards: **a server started by the app stays running**, by design, in its own session. Its shells have the app's small environment, not your shell's, until they read their own startup files.
6. **Finding herdr from the Dock.** With herdr in `~/.local/bin` or Homebrew it is found. Move it somewhere else: it says herdr is missing. Name it in the machine's settings. Shell startup files are never read, on purpose. `XDG_CONFIG_HOME` set only in a shell's startup files is not seen by a Dock app, so the socket is looked for in `~/.config/herdr`: set it with `launchctl setenv` or accept this. Not run.
7. **Files on this Mac raise TCC prompts in this app's name.** Open `~/Documents`, `~/Desktop`, `~/Downloads` in the browser: expect the system's prompt the first time, after a person's own click, and "permission denied" in the list on Don't Allow. Probing this was not allowed, so what it does is expected and not observed. A listing of `~` itself should raise none.
8. A signed or sandboxed Release build: `posix_spawn` and a socket under `~/.config` need no sandbox. **An app in the App Sandbox could do neither**, so a sandboxed build has no Local machine as written. Decided: the Mac is distributed with Developer ID and notarized, with no sandbox (see "Before TestFlight and a release").

## 10. Passwords with a real server (M5)

`sshd` running as an unprivileged user cannot check a password, and a throwaway account would be a change to the system, so a password has only gone through `MiniSSHServer`: real libssh2 password and keyboard-interactive authentication, the real probe and key installer, an exec running a real `sh` in a temporary home. It has no streamlocal, so a password has not reached a real herdr. To verify, against a machine that allows it:

1. Add a host with a password. Test: every stage passes, and Trust asks first. A wrong password says so at the login stage, and the machine goes to `attention`, with no retries.
2. Its workspace, a terminal, and files work as with a key.
3. On a key's Install, use a one-time password on a machine with `PasswordAuthentication yes`. Then log in with that key. Nothing of the password is in the data directory.
4. A server that only offers `keyboard-interactive`, such as one with PAM and 2FA: the first prompt gets the password, and a second prompt fails plainly.

## 11. Links from outside the app (M5)

Tested through the system on the simulator. On a Mac nothing was opened from outside, as `open nyaterminal://...` from a script would reach whichever build macOS has registered, which may be a real one with a real Local machine. By hand, on a Debug build: `open 'nyaterminal://files/<uuid of a machine>?path=/tmp'` asks first, and Cancel does nothing. So does a pane link. `nyaterminal://machine/<uuid>` goes at once.

## 12. A real iOS background (M5)

The background task is unit-tested as a state machine with a stand-in for `UIApplication`. Whether the system gives what it says was not observed, as the simulator does not hold an app to it. On a device: start an upload of a few hundred MB, press Home, wait a minute, come back. Expect it to have gone on for up to about 30 seconds, then to retry and go on from what the server acknowledged.

## 13. Network and devices

Not run, because each needs real hardware or a network that can be cut without cutting this session:

1. A Mac sleeping with a machine in backoff, and waking (listed under the Mac's workspace UI too). A real network change on a phone, Wi-Fi to cellular.
2. iOS on a real device at all, and iPad with a hardware keyboard. Rotation, Dynamic Type and the audit ran on simulators.
3. Hours rather than minutes. The soak ran for 22.

## 14. The UI restructure (not for a prompt)

M5 left these to the restructure. What became of each, and what a person still has to check, is below. The restructure itself is in
"Decisions from the UI restructure" in `docs/ARCHITECTURE.md`.

1. **Whole iPhone and iPad runs**: see that section for the runs on the final tree.
2. **The accessibility audit** ignores named elements now, each with its reason, in `NyaiOSAuditAllowances.swift`, instead of whole
   categories.
3. **`scripts/check.sh` with the app builds**: run on the final tree.
4. **Typing into the host form on its side** (`testP4Landscape`): fixed in the test's reveal helper, not the app. A field scrolled
   over the sheet's bar was taken for clear, and a drag with the keyboard up overshot the thin band left on its side. See
   `docs/TESTING.md`. Passed on the iPhone after the fix; the app's form itself was never at fault.

### By hand, on a Mac Debug build

The automation sends real events through the window, from inside the process. A person's own mouse and trackpad were not used:

1. **Clicks in a program, on a server that has the mouse.** Restart the default session's server first if `herdr --version` is newer than
   the version on the machine's page (the owner's was 0.9.1 under a 0.9.3 binary, which is why clicks did nothing). Then `vim` with
   `:set mouse=a`: click a line, drag a selection, scroll, right-click. `htop`: click a column header to sort.
2. **The notice on a server without the mouse**: on `lyn` (0.9.0) click in a pane once. A notice names 0.9.0 and 0.9.2 and goes after a
   few seconds. Clicking again says nothing until the pane reattaches.
3. **A right-click on selected text** opens libghostty's Copy menu, and anywhere else goes to the program.
4. **The Settings window**: ⌘, and the gear under the sidebar. Its glass is not drawn in the scripted screenshots (§3). Machines, Keys
   and General; editing a host, testing it, deleting it; Generate Key from the File menu opens Settings with its sheet.
5. **The Files panel**: ⌥⌘F and the folder button, beside a workspace. Change directory in the selected pane's shell, and the panel
   follows. A pane's Files Here starts it there. Drag a file in from the Finder (§7).
6. **The toolbar's tabs**: many tabs, long names, and tabs named by number, which show their pane's title.
7. **Quick Look with the app in front**: select a file in the Files panel, Space shows it, Space again closes it, and Escape too. Scripted, the
   panel was shown and its file checked; closing it needs the app active, which macOS refused while the owner was using the Mac, so close
   was seen only in the model.
8. **Restart on the default session.** Never run by automation, on purpose. On the owner's Mac, whose server answers 0.9.1 under a 0.9.3
   binary: the machine's page says so; Restart herdr Server…, confirm; afterwards the page says 0.9.3, Mouse input Available, and a program
   that was running in a pane (an agent, `vim`) is still running.
9. **Hover and selection in the sidebar**: hover feedback on rows; a machine row stays accent-coloured when clicked; a workspace row turns grey
   because its terminal takes the keyboard, by design.

### By hand, on iOS

1. The Files sheet on an iPhone at its two heights, and the panel beside a workspace on an iPad in landscape and portrait.
2. Settings from the gear, and Machine Settings from a machine's page, on both.
3. On a real phone (see "The phone" in `docs/ARCHITECTURE.md`): the keyboard's bar, its smaller keys and the paste circle level with
   them, with the software keyboard and with a hardware one attached; a pinch and a drag on an image preview; the title's menu and the
   "…" menu with several tabs and split panes. The simulator showed each, a finger did not.

## 15. The review's fixes (not for a prompt)

What the fixes after the independent review could not run here, and what a person should check:

1. **Dropping onto a terminal by hand.** Tested at the level of the surface: libghostty's own text path and an `NSDraggingInfo` stand-in on a
   real Mac surface (`SurfacePasteTests`). A real drag was not made. Mac: drag text from TextEdit onto a pane: one paste, with no question. Drag a file from the Finder: it is uploaded, and its remote path pasted. iOS (iPad, Split View): drag text and a photo
   from Photos or Files onto a pane: the same. **The iOS drop target (`TerminalDropTarget`) was only built, never run**: XCUITest cannot
   drag from another app.
2. **fish as a login shell.** Not installed here. Every command line went through `/bin/sh`, bash, zsh, csh and tcsh (`LoginShellTests`);
   for fish it rests on its documented quoting. On a machine whose account uses fish: add it, see it connect, Start Server and Restart.
3. **iPad with two windows**: one in the background, the other still showing a pane: its stream stays (`SceneActivity`, unit-tested only).
4. **A Mac whose main window was never opened**: open Settings first (⌘, from the Dock menu or a relaunch with only Settings), add a
   host: it is added to those already there.

## 16. iCloud sync (needs a signed build, an account, and a first signing that may prompt)

`CloudSyncTests` run the coordinator against an in-memory CloudKit with several devices. **The CloudKit transport, the
key-value store and the pushes have never run**: they need a build signed with a provisioning profile that has iCloud, which
the first signing makes and which may ask for the login keychain's password (`codesign` and the private key).

Once, on the Mac with the account that owns team `69SRA4N9BH`:

1. `xcodegen generate`, open `NyaTerminal.xcodeproj`, and build `NyaMac` and `NyaiOS` for a device. Automatic signing
   registers `moe.lyn.nyaterminal` with iCloud (CloudKit), push and keychain sharing, and makes the container
   `iCloud.moe.lyn.nyaterminal`. **A container cannot be deleted.** Allow `codesign` to use the key if asked.
2. In the CloudKit Console, the container's Development environment has the record types `Machine`, `Key` and `KnownHost`
   after the first save. Before a TestFlight or App Store build, deploy the schema to Production.

Then, with a Mac and an iPhone on the same Apple ID, both signed in to iCloud. **A Debug build on your own Apple ID writes
the account's passwords and keys into its unencrypted development file once step 8 turns secret sync on**: run step 8 with a
test Apple ID, or in builds signed for development but configured Release.



3. Settings › General › iCloud on both says "Up to date". Add a machine on the Mac: it is on the phone within seconds,
   connecting, whatever the Mac's "Connect on this device" says.
4. Turn "Connect on this device" off on the phone: the Mac's stays on.
5. Edit the machine on the phone: the Mac has the edit. Edit it on both while one is offline: the later edit wins.
6. Turn "Only on this device" on, on the Mac, and confirm: the machine goes from the phone, and stays on the Mac.
7. Accept a host key on the Mac: a machine on the phone waiting on it connects.
8. A password machine and a key made on one arrive on the other and connect. A key record sent by a build that still had
   the "Sync keys and passwords" switch, without its private part, is filled in by the device that has the key on its first
   connection with a later build: the phone's `mb3` for `nbdev` arrives (CloudKit Console, Production data, the record's
   `secret` field present).
9. Change the sidebar style on one: the other follows.
10. Quit the phone app, change something on the Mac, open the phone app: it is there on foreground.
11. Sign out of iCloud on the phone: Settings says to sign in, and the machines stay.
12. Drag a machine up or down in the Mac's sidebar and in Settings › Machines, with the real pointer: the row dims, the line
    shows where it goes, it lands there, and a click still chooses the row. The phone has the same order on its next sync.
    Keep one machine only on the Mac, between two synced ones: after moves on the phone it stays where it was put on the
    Mac. A scripted run drags with events made in the app and sent through the window (`RowReorder`), as AppKit sends a
    person's, but not through the window server: build 5's list `onMove` passed a test through the model and did nothing
    for a person.
13. Unsigned Mac Debug build from `scripts/check.sh`: Settings says iCloud is not available in this build, and the app does
    not stop when it starts.

## 17. Before TestFlight and a release

The procedure for each release is `docs/RELEASING.md`; this is what is still to check by hand.

What the repository now carries: the version from `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` (`project.yml`, one place
for both apps), a privacy manifest in both apps, the open source notices in Settings › About, and the hardened runtime on the
Mac. iOS 0.1.0 (1) went to TestFlight on 2026-11-04 through `scripts/release-ios.sh`, and the Mac's 0.1.0 (1) was signed,
notarized and installed in /Applications the same day through `scripts/release-mac.sh`. In order:

1. Sections 1 and 16 first: the Keychain and iCloud have never run in a signed build.
2. CloudKit: the schema is `CloudKit/schema.ckdb` (SyncItem.Kind's record types, CloudKitRecords' encrypted fields).
   `scripts/cloudkit-schema.sh import` writes it into Development, with a management token saved by
   `xcrun cktool save-token --type management --method file`. Production can be changed from the CloudKit Console only (Deploy
   Schema Changes…), and a signed Release build talks to Production only: with no schema there every save fails. A change to
   the record types is a change to the file, imported and deployed before the build that uses it ships. Production only adds.
3. App Store Connect: the app (Nya Terminal, `moe.lyn.nyaterminal`, id 6830545849) exists. Export compliance: the Account
   Holder answered no non-exempt encryption for builds 1 to 3 in App Store Connect (SSH through the app's own OpenSSL and
   libssh2, standard algorithms, not on the French store), and from build 4 the Info.plist says so
   (`ITSAppUsesNonExemptEncryption` NO), so App Store Connect stops asking. YES needs a compliance code, which App Store Connect
   gives only for proprietary algorithms or the French store; YES without one is refused at upload (ITMS-90592), and an answer
   of YES through the API is not taken without a declaration. Selling in France needs the French declaration first. App
   Privacy: no data collected, no tracking; what syncs goes to the person's own iCloud.
4. Raise `CURRENT_PROJECT_VERSION` for every upload, and `MARKETING_VERSION` for every release.
5. iOS: `scripts/release-ios.sh [--external] [--notes FILE]` with an App Store Connect API key (Admin) in `ASC_KEY_PATH`,
   `ASC_KEY_ID`, `ASC_ISSUER_ID` archives, signs in the cloud, uploads, waits for processing and checks the build carries its export compliance answer;
   `--external` also submits for Beta App Review (refused while another build of the version is in review). Xcode turns `aps-environment` to production on export. TestFlight groups: Internal
   (the account's own people, no review) and Public (a public link, after Beta App Review). In the
   upload's email or the build's page, look for ITMS-91053 (a required-reason API missing from the privacy manifest) and add
   what it names to `Apps/Shared/PrivacyInfo.xcprivacy`.
6. Mac: `scripts/release-mac.sh [--install]`. It signs with a Developer ID certificate whose key is on this Mac, in a keychain
   of its own made once by `scripts/setup-mac-signing.sh` (no Keychain prompt), and a Developer ID provisioning profile, which
   is what lets a Developer ID app use iCloud and the Keychain group. Only the Account Holder can make the certificate, and an
   API key may not use the cloud-managed one, so automatic signing does not work here. The script checks the signature, the
   hardened runtime, the entitlements (`icloud-container-environment` `Production`, `aps-environment` `production`, the
   container, the key-value store, the Keychain group) and the profile, notarizes and staples the app and then the signed disk
   image, and asks Gatekeeper and `syspolicy_check`. What it hands out is `.build/release/mac/nyaterminal-<version>-<build>.dmg`;
   `scripts/install-mac.sh` puts the app from that disk image in /Applications (`--install` does it at the end).
   Run it on a Mac that has never seen a Debug build: it
   opens with no Gatekeeper warning, the Local machine starts herdr under the hardened runtime, iCloud reaches the
   Production container, and Keychain items survive an update to a newer build.
7. Settings › About on both: the version line shows the release's version and build, and Open Source Licenses opens.
