import Foundation
@testable import NyaCore
@testable import NyaTerminalUI
import XCTest

final class TerminalOwnershipTests: XCTestCase {
    func testAutomaticTerminalEmulatorRepliesAreNotGenuineUserInput() {
        let nonUserSamples: [(String, String)] = [
            ("Focus In", "\u{1B}[I"),
            ("Focus Out", "\u{1B}[O"),
            ("DA1 Primary", "\u{1B}[?62;22c"),
            ("DA2 Secondary", "\u{1B}[>1;10;0c"),
            ("DA3 Tertiary", "\u{1B}[=0c"),
            ("DSR status OK", "\u{1B}[0n"),
            ("CPR cursor position", "\u{1B}[24;80R"),
            ("DECXCPR extended cursor position", "\u{1B}[?24;80R"),
            ("DECRQM mode report", "\u{1B}[?2004;2$y"),
            ("DECRQM ANSI mode report", "\u{1B}[4;2$y"),
            ("Kitty keyboard flags response", "\u{1B}[?1u"),
            ("Kitty keyboard zero flags", "\u{1B}[?0u"),
            ("XTWINOPS pixel size", "\u{1B}[4;800;1200t"),
            ("XTWINOPS cell size", "\u{1B}[6;16;8t"),
            ("XTWINOPS text area size", "\u{1B}[8;30;120t"),
            ("XTWINOPS state open", "\u{1B}[1t"),
            ("XTWINOPS state iconified", "\u{1B}[2t"),
            ("XTWINOPS window position", "\u{1B}[3;100;200t"),
            ("XTWINOPS screen pixel size", "\u{1B}[5;1080;1920t"),
            ("XTWINOPS report 7", "\u{1B}[7t"),
            ("XTWINOPS screen char size", "\u{1B}[9;50;160t"),
            ("Mode 2048 in-band resize report", "\u{1B}[48;30;120;600;960t"),
            ("XTQMODKEYS modifyOtherKeys reply", "\u{1B}[>4;2m"),
            ("XTQMODKEYS level 0 reply", "\u{1B}[>4;0m"),
            ("XTSMGRAPHICS color register reply", "\u{1B}[?1;0;256S"),
            ("XTSMGRAPHICS sixel geometry reply", "\u{1B}[?2;0;1000;1000S"),
            ("OSC 11 background color reply BEL", "\u{1B}]11;rgb:1c1c/1e1e/2222\u{07}"),
            ("OSC 10 foreground color reply ST", "\u{1B}]10;rgb:d8d8/dada/dddd\u{1B}\\"),
            ("OSC 4 palette reply", "\u{1B}]4;0;rgb:0000/0000/0000\u{1B}\\"),
            ("OSC 21 Kitty color reply", "\u{1B}]21;background=rgb:1c1c/1e1e/2222\u{1B}\\"),
            ("OSC 52 clipboard reply", "\u{1B}]52;c;aGVsbG8=\u{07}"),
            ("OSC 5522 Kitty clipboard reply", "\u{1B}]5522;type=read:status=OK\u{1B}\\"),
            ("OSC 7501 probe reply", "\u{1B}]7501;v=1;caps=notify\u{1B}\\"),
            ("XTVERSION DCS reply", "\u{1B}P>|ghostty 1.2.0\u{1B}\\"),
            ("XTGETTCAP DCS reply", "\u{1B}P1+r544E=787465726D\u{1B}\\"),
            ("DECRQSS DCS reply", "\u{1B}P1$r0m\u{1B}\\"),
            ("Kitty graphics APC reply", "\u{1B}_Gi=31;OK\u{1B}\\"),
            ("SGR passive mouse hover (no button)", "\u{1B}[<35;12;8M"),
            ("SGR passive hover with Shift modifier", "\u{1B}[<39;12;8M"),
            ("Legacy X10 passive mouse hover (Cb = 0x20 + 35 = 'C')", "\u{1B}[MC00"),
            ("Legacy X10 passive hover with Shift (Cb = 0x20 + 39 = 'G')", "\u{1B}[MG00"),
            ("Legacy X10 passive hover with Meta/Ctrl (Cb = 0x20 + 51 = 'S')", "\u{1B}[MS00"),
            ("Concatenated focus + DA1 + OSC11", "\u{1B}[I\u{1B}[?62c\u{1B}]11;rgb:0000/0000/0000\u{07}"),
            ("Empty buffer", ""),
        ]

        for (label, sample) in nonUserSamples {
            XCTAssertFalse(
                TerminalInputClassifier.isGenuineUserInput(Data(sample.utf8)),
                "Expected non-user classification for: \(label)"
            )
        }
    }

    func testLegacyX10AndUTF8WideMouseHoverClassification() {
        // Non-user passive hover sequences (mode ?1003h / ?1005h):
        // Cb = 0x20 + button_bits; motion (0x20) + no button (0x03) = 0x23 -> Cb = 0x43 ('C'),
        // Shift + hover = 0x27 -> Cb = 0x47 ('G').
        let passiveHoverBytes: [(String, [UInt8])] = [
            ("X10 passive hover ASCII coords", Array("\u{1B}[MC00".utf8)),
            ("X10 passive hover with Shift modifier", Array("\u{1B}[MG00".utf8)),
            (
                "UTF-8 ?1005h wide-column (>95) 2-byte UTF-8 coords (col 96, row 97)",
                [0x1B, 0x5B, 0x4D, 0x43, 0xC2, 0x80, 0xC2, 0x81]
            ),
            (
                "UTF-8 ?1005h wide-column (>95) mixed 2-byte col + ASCII row",
                [0x1B, 0x5B, 0x4D, 0x47, 0xC3, 0xA0, 0x35]
            ),
            (
                "Chained UTF-8 wide-column hover + ASCII hover",
                [0x1B, 0x5B, 0x4D, 0x43, 0xC2, 0x80, 0xC2, 0x81, 0x1B, 0x5B, 0x4D, 0x47, 0x30, 0x30]
            ),
            (
                "Raw X10 high-byte coords (2 bytes >= 0x20)",
                [0x1B, 0x5B, 0x4D, 0x43, 0xC2, 0x80]
            ),
        ]

        for (label, bytes) in passiveHoverBytes {
            XCTAssertFalse(
                TerminalInputClassifier.isGenuineUserInput(Data(bytes)),
                "Expected non-user classification for: \(label)"
            )
        }

        // Genuine user input sequences that MUST remain `true`:
        let genuineUserBytes: [(String, [UInt8])] = [
            ("Legacy X10 left button press (Cb = 0x20 ' ')", Array("\u{1B}[M 00".utf8)),
            ("Legacy X10 button release (Cb = 0x23 '#')", Array("\u{1B}[M#00".utf8)),
            ("Legacy X10 left button drag (Cb = 0x40 '@')", Array("\u{1B}[M@00".utf8)),
            ("Legacy X10 wheel up (Cb = 0x60 '`')", Array("\u{1B}[M`00".utf8)),
            ("Legacy X10 wheel (Cb = 0x63 'c')", Array("\u{1B}[Mc00".utf8)),
            ("Legacy X10 bit-6 set (Cb = 0x20 + 0x63 = 0x83)", [0x1B, 0x5B, 0x4D, 0x83, 0x30, 0x30]),
            ("Ctrl+C inside CSI M prefix (Cb = 0x03)", [0x1B, 0x5B, 0x4D, 0x03, 0x30, 0x30]),
            ("Ctrl+C after hover Cb (coord < 0x20)", [0x1B, 0x5B, 0x4D, 0x43, 0x03, 0x30]),
            ("Truncated CSI M hover missing coords", [0x1B, 0x5B, 0x4D, 0x43]),
            (
                "UTF-8 wide hover followed by genuine keystroke",
                [0x1B, 0x5B, 0x4D, 0x43, 0xC2, 0x80, 0xC2, 0x81, 0x61]
            ),
        ]

        for (label, bytes) in genuineUserBytes {
            XCTAssertTrue(
                TerminalInputClassifier.isGenuineUserInput(Data(bytes)),
                "Expected genuine user classification for: \(label)"
            )
        }
    }

    func testGenuineUserInputAlwaysClaimsOwnership() {
        let userSamples: [(String, String)] = [
            ("Plain ASCII char", "a"),
            ("Return key", "\r"),
            ("Ctrl+C", "\u{03}"),
            ("Escape key", "\u{1B}"),
            ("Arrow Up", "\u{1B}[A"),
            ("Arrow Down", "\u{1B}[B"),
            ("F4 key CSI S", "\u{1B}[S"),
            ("Shift+F4 key CSI 1;2S", "\u{1B}[1;2S"),
            ("Page Up", "\u{1B}[5~"),
            ("Kitty key press (Ctrl+C CSI u)", "\u{1B}[99;5u"),
            ("SGR left mouse click", "\u{1B}[<0;12;8M"),
            ("SGR left mouse release", "\u{1B}[<0;12;8m"),
            ("SGR left mouse drag", "\u{1B}[<32;12;8M"),
            ("SGR mouse wheel up", "\u{1B}[<64;12;8M"),
            ("SGR mouse wheel down", "\u{1B}[<65;12;8M"),
            ("UTF-8 CJK text", "你好世界"),
            ("Focus In followed by real keystroke", "\u{1B}[Iecho hi\r"),
            ("Bracketed paste", "\u{1B}[200~hello world\u{1B}[201~"),
        ]

        for (label, sample) in userSamples {
            XCTAssertTrue(
                TerminalInputClassifier.isGenuineUserInput(Data(sample.utf8)),
                "Expected genuine user classification for: \(label)"
            )
        }
    }

    func testControllerMatchesSelfForRemoteAndLocalDaemons() {
        // Remote host: exact node ID match
        XCTAssertTrue(
            GhosttyWindowSession.controllerMatchesSelf(
                controller: "ios-device-abc",
                nodeId: "aya-1_main",
                localNodeId: "ios-device-abc"
            )
        )
        XCTAssertFalse(
            GhosttyWindowSession.controllerMatchesSelf(
                controller: "macbook-xyz",
                nodeId: "aya-1_main",
                localNodeId: "ios-device-abc"
            )
        )

        // Nil / empty controller never matches
        XCTAssertFalse(
            GhosttyWindowSession.controllerMatchesSelf(
                controller: nil,
                nodeId: "aya-1_main",
                localNodeId: "mac-client-abc"
            )
        )

        // Co-located Unix socket carrier matches `<host>-local-<sub_id>`, while remote carriers do not
        XCTAssertTrue(
            GhosttyWindowSession.controllerMatchesSelf(
                controller: "mac-host-1-local-7",
                nodeId: "mac-host-1",
                localNodeId: "mac-client-abc",
                activeCarrier: "local-unix"
            )
        )
        XCTAssertFalse(
            GhosttyWindowSession.controllerMatchesSelf(
                controller: "mac-host-1-local-7",
                nodeId: "mac-host-1",
                localNodeId: "ios-client-xyz",
                activeCarrier: "direct-tcp"
            )
        )
        XCTAssertFalse(
            GhosttyWindowSession.controllerMatchesSelf(
                controller: "mac-host-1-local-7",
                nodeId: "mac-host-1",
                localNodeId: "ios-client-xyz",
                activeCarrier: "relay-wss"
            )
        )
    }

    func testPassiveAttachNeverStealsControl() {
        var state = TerminalControlClaimState()
        XCTAssertEqual(state.recordLocalViewport(cols: 46, rows: 38), .none)

        let attach = state.beginAttach()
        XCTAssertEqual(attach.cols, 46)
        XCTAssertEqual(attach.rows, 38)
        XCTAssertFalse(attach.takeControl, "passive attach must not claim control")

        XCTAssertEqual(state.completeAttach(attachCols: 46, attachRows: 38), .none)
        state.recordRemoteResize(cols: 140, rows: 45, isSelfController: false)

        // Subsequent passive viewport changes report dimensions without stealing control
        XCTAssertEqual(state.recordLocalViewport(cols: 48, rows: 40), .none)
        XCTAssertEqual(
            state.consumeDebouncedPassiveResize(cols: 48, rows: 40),
            .sendResize(cols: 48, rows: 40, takeControl: false)
        )
    }

    func testClaimBeforeLayoutDefersUntilRealViewportThenTakesControlOnAttach() {
        var state = TerminalControlClaimState()
        let t0 = Date(timeIntervalSince1970: 1_000)

        // User taps terminal in iOS sidebar before Ghostty finishes initial layout
        XCTAssertEqual(state.requestClaim(now: t0), .none)
        XCTAssertTrue(state.pendingTakeControl)

        // Ghostty measures the real iPhone viewport
        XCTAssertEqual(state.recordLocalViewport(cols: 46, rows: 38, now: t0), .none)

        // Initial attach immediately uses real dims AND takeControl: true (single RPC, zero dummy flash)
        let attach = state.beginAttach(now: t0)
        XCTAssertEqual(attach.cols, 46)
        XCTAssertEqual(attach.rows, 38)
        XCTAssertTrue(attach.takeControl)

        XCTAssertEqual(state.completeAttach(attachCols: 46, attachRows: 38, now: t0), .none)
    }

    func testClaimBeforeLayoutWithFallbackAttachNeverFlashesDummyDims() {
        var state = TerminalControlClaimState()
        let t0 = Date(timeIntervalSince1970: 1_000)

        // Claim requested before layout completes
        XCTAssertEqual(state.requestClaim(now: t0), .none)

        // 120ms fallback triggers attach BEFORE Ghostty measures viewport -> must NOT claim with dummy 100x30
        let attach = state.beginAttach(now: t0)
        XCTAssertEqual(attach.cols, 100)
        XCTAssertEqual(attach.rows, 30)
        XCTAssertFalse(attach.takeControl)
        XCTAssertTrue(state.pendingTakeControl)

        XCTAssertEqual(state.completeAttach(attachCols: 100, attachRows: 30, now: t0), .none)

        // As soon as real viewport settles, immediately emit takeControl: true with real dims
        XCTAssertEqual(
            state.recordLocalViewport(cols: 46, rows: 38, now: t0.addingTimeInterval(0.05)),
            .sendResize(cols: 46, rows: 38, takeControl: true)
        )
        XCTAssertFalse(state.pendingTakeControl)
    }

    func testClaimWhileAttachInFlightEmitsImmediateTakeControlOnCompletion() {
        var state = TerminalControlClaimState()
        let t0 = Date(timeIntervalSince1970: 1_000)

        XCTAssertEqual(state.recordLocalViewport(cols: 120, rows: 40, now: t0), .none)
        let attach = state.beginAttach(now: t0)
        XCTAssertFalse(attach.takeControl)

        // User clicks terminal while attach RPC is still in flight
        XCTAssertEqual(state.requestClaim(now: t0.addingTimeInterval(0.02)), .none)
        XCTAssertTrue(state.pendingTakeControl)

        // Attach completes -> immediately sends takeControl: true
        XCTAssertEqual(
            state.completeAttach(attachCols: 120, attachRows: 40, now: t0.addingTimeInterval(0.04)),
            .sendResize(cols: 120, rows: 40, takeControl: true)
        )
        XCTAssertFalse(state.pendingTakeControl)
    }

    func testClaimWhenOtherDeviceOwnsTakesOverImmediatelyAndCoalescesDuplicates() {
        var state = TerminalControlClaimState()
        let t0 = Date(timeIntervalSince1970: 2_000)

        XCTAssertEqual(state.recordLocalViewport(cols: 140, rows: 45, now: t0), .none)
        _ = state.beginAttach(now: t0)
        _ = state.completeAttach(attachCols: 140, attachRows: 45, now: t0)

        // Phone took over (46x38)
        state.recordRemoteResize(cols: 46, rows: 38, isSelfController: false)

        // Mac window becomes key -> immediately claims control with Mac's 140x45
        XCTAssertEqual(
            state.requestClaim(confirmedControllerOverride: false, now: t0),
            .sendResize(cols: 140, rows: 45, takeControl: true)
        )

        // mouseDown 5ms later on the same click is coalesced (no duplicate RPC)
        XCTAssertEqual(
            state.requestClaim(confirmedControllerOverride: false, now: t0.addingTimeInterval(0.005)),
            .none
        )

        // Daemon confirms Mac is now controller with 140x45 -> further clicks are no-ops!
        state.recordRemoteResize(cols: 140, rows: 45, isSelfController: true)
        XCTAssertEqual(
            state.requestClaim(confirmedControllerOverride: true, now: t0.addingTimeInterval(1.0)),
            .none
        )

        // Phone takes over again -> dedupe cleared so immediate Mac click claims without waiting
        state.recordRemoteResize(cols: 46, rows: 38, isSelfController: false)
        XCTAssertEqual(
            state.requestClaim(confirmedControllerOverride: false, now: t0.addingTimeInterval(1.05)),
            .sendResize(cols: 140, rows: 45, takeControl: true)
        )
    }

    func testIdleReconnectRemainsPassiveWhileFreshActiveClaimCarriesAcrossReconnect() {
        var state = TerminalControlClaimState()
        let t0 = Date(timeIntervalSince1970: 3_000)

        XCTAssertEqual(state.recordLocalViewport(cols: 46, rows: 38, now: t0), .none)
        _ = state.beginAttach(now: t0)
        _ = state.completeAttach(attachCols: 46, attachRows: 38, now: t0)
        state.recordRemoteResize(cols: 140, rows: 45, isSelfController: false)

        // 1. Idle background reconnect (no recent claim) -> strictly passive
        state.prepareReattach(explicitClaim: false, now: t0)
        let passiveAttach = state.beginAttach(now: t0)
        XCTAssertFalse(passiveAttach.takeControl)
        _ = state.completeAttach(attachCols: 46, attachRows: 38, now: t0)
        state.recordRemoteResize(cols: 140, rows: 45, isSelfController: false)

        // 2. User foregrounds iPhone while viewing this terminal (socket is dead, reconnects 0.3s later)
        XCTAssertEqual(
            state.requestClaim(confirmedControllerOverride: false, now: t0.addingTimeInterval(1.0)),
            .sendResize(cols: 46, rows: 38, takeControl: true)
        )
        state.prepareReattach(explicitClaim: false, now: t0.addingTimeInterval(1.3))
        let carriedAttach = state.beginAttach(now: t0.addingTimeInterval(1.3))
        XCTAssertTrue(carriedAttach.takeControl, "fresh unconfirmed active claim must carry across reconnect")
        _ = state.completeAttach(attachCols: 46, attachRows: 38, now: t0.addingTimeInterval(1.35))
        state.recordRemoteResize(cols: 46, rows: 38, isSelfController: true)

        // 3. Once confirmed and later lost to Mac, an idle reconnect 1s later must NOT steal back
        state.recordRemoteResize(cols: 140, rows: 45, isSelfController: false)
        state.prepareReattach(explicitClaim: false, now: t0.addingTimeInterval(2.0))
        let postConfirmReconnect = state.beginAttach(now: t0.addingTimeInterval(2.0))
        XCTAssertFalse(postConfirmReconnect.takeControl)
    }

    func testSwitchingAwayCancelsPendingClaim() {
        var state = TerminalControlClaimState()
        let t0 = Date(timeIntervalSince1970: 4_000)

        XCTAssertEqual(state.requestClaim(now: t0), .none)
        XCTAssertTrue(state.pendingTakeControl)

        // User immediately switches away to another window before layout/attach completes
        state.setActiveInUI(false)
        XCTAssertFalse(state.pendingTakeControl)

        XCTAssertEqual(state.recordLocalViewport(cols: 46, rows: 38, now: t0), .none)
        let attach = state.beginAttach(now: t0)
        XCTAssertFalse(attach.takeControl)
    }

    @MainActor
    func testFleetStoreSelectWindowBumpsUserSelectionRevisionEvenWhenSameWindow() {
        let store = FleetStore()
        let sel1 = WindowSelection(nodeId: "host-a", windowId: "w1")
        let sel2 = WindowSelection(nodeId: "host-a", windowId: "w2")

        XCTAssertEqual(store.userSelectionRevision, 0)

        // Direct selection bumps revision
        store.selectWindow(sel1)
        XCTAssertEqual(store.selection, sel1)
        XCTAssertEqual(store.userSelectionRevision, 1)

        // Re-clicking/re-tapping the ALREADY selected window still bumps revision so it claims control
        store.selectWindow(sel1)
        XCTAssertEqual(store.selection, sel1)
        XCTAssertEqual(store.userSelectionRevision, 2)

        // Switching to a different window bumps revision
        store.selectWindow(sel2)
        XCTAssertEqual(store.selection, sel2)
        XCTAssertEqual(store.userSelectionRevision, 3)

        // Passive assignment does not bump revision
        store.selection = sel1
        XCTAssertEqual(store.userSelectionRevision, 3)
    }

    func testInactiveOrBackgroundSessionNeverClaimsResizesOrCarriesAcrossReconnect() {
        var state = TerminalControlClaimState()
        let t0 = Date(timeIntervalSince1970: 5_000)

        XCTAssertEqual(state.recordLocalViewport(cols: 46, rows: 38, now: t0), .none)
        _ = state.beginAttach(now: t0)
        _ = state.completeAttach(attachCols: 46, attachRows: 38, now: t0)
        state.recordRemoteResize(cols: 171, rows: 58, isSelfController: false)

        // User briefly tapped iPhone (arming carry window), then swiped to background (.inactive).
        XCTAssertEqual(
            state.requestClaim(confirmedControllerOverride: false, now: t0),
            .sendResize(cols: 46, rows: 38, takeControl: true)
        )
        state.setActiveInUI(false)
        XCTAssertFalse(state.pendingTakeControl)

        // While inactive/background: claims, passive debounced resizes, and reattaches are all blocked/passive.
        XCTAssertEqual(
            state.requestClaim(confirmedControllerOverride: false, now: t0.addingTimeInterval(0.5)),
            .none
        )
        XCTAssertFalse(state.pendingTakeControl)
        XCTAssertEqual(state.consumeDebouncedPassiveResize(cols: 48, rows: 40), .none)

        state.prepareReattach(explicitClaim: false, now: t0.addingTimeInterval(0.6))
        XCTAssertFalse(state.beginAttach(now: t0.addingTimeInterval(0.6)).takeControl)

        state.prepareReattach(explicitClaim: true, now: t0.addingTimeInterval(0.7))
        XCTAssertFalse(state.beginAttach(now: t0.addingTimeInterval(0.7)).takeControl)

        // Returning to foreground later must NOT resurrect the cleared pre-background carry window.
        state.setActiveInUI(true)
        state.prepareReattach(explicitClaim: false, now: t0.addingTimeInterval(1.0))
        XCTAssertFalse(state.beginAttach(now: t0.addingTimeInterval(1.0)).takeControl)
    }

    func testConfirmedSessionWakeReclaimCarriesWhileLiveTakeoverClearsCarry() {
        var state = TerminalControlClaimState()
        let t0 = Date(timeIntervalSince1970: 6_000)

        XCTAssertEqual(state.recordLocalViewport(cols: 171, rows: 58, now: t0), .none)
        _ = state.beginAttach(now: t0)
        _ = state.completeAttach(attachCols: 171, attachRows: 58, now: t0)
        state.recordRemoteResize(cols: 171, rows: 58, isSelfController: true)

        // Case A: Mac wakes from sleep (local state still thinks it is confirmed on a secretly dead
        // socket). Clicking Mac refreshes carry window (0 RPC) so the reconnect 0.4s later takes control.
        XCTAssertEqual(
            state.requestClaim(confirmedControllerOverride: true, now: t0.addingTimeInterval(1.0)),
            .none
        )
        state.prepareReattach(explicitClaim: false, now: t0.addingTimeInterval(1.4))
        XCTAssertTrue(
            state.beginAttach(now: t0.addingTimeInterval(1.4)).takeControl,
            "fresh explicit click on stale-confirmed Mac session must carry across wake reconnect"
        )
        _ = state.completeAttach(attachCols: 171, attachRows: 58, now: t0.addingTimeInterval(1.45))
        state.recordRemoteResize(cols: 171, rows: 58, isSelfController: true)

        // Case B: User clicks Mac (refreshes carry window), then iPhone takes over on LIVE stream ->
        // carry window MUST be cleared so a subsequent transient reconnect never steals back!
        XCTAssertEqual(
            state.requestClaim(confirmedControllerOverride: true, now: t0.addingTimeInterval(2.0)),
            .none
        )
        state.recordRemoteResize(cols: 46, rows: 38, isSelfController: false)
        state.prepareReattach(explicitClaim: false, now: t0.addingTimeInterval(2.5))
        XCTAssertFalse(
            state.beginAttach(now: t0.addingTimeInterval(2.5)).takeControl,
            "losing control on a live stream must clear carry window so reconnect stays passive"
        )
    }

    @MainActor
    func testFleetStoreSuspendDefersReconnectCallbacksUntilResume() {
        let store = FleetStore()
        store.setNodesForTesting([
            CoreNodeInfo(
                nodeId: "host-mbp",
                displayName: "MBP",
                platform: "macos",
                isHost: true,
                isClient: false,
                online: true,
                connected: true,
                activeCarrier: "direct-tcp",
                lastSeenUnix: 100,
                lanEndpoints: [],
                publicEndpoints: [],
                labels: [:],
                version: "0.4.0",
                upgrade: nil,
                windows: []
            ),
            CoreNodeInfo(
                nodeId: "host-offline",
                displayName: "Offline",
                platform: "linux",
                isHost: true,
                isClient: false,
                online: false,
                connected: false,
                activeCarrier: nil,
                lastSeenUnix: 100,
                lanEndpoints: [],
                publicEndpoints: [],
                labels: [:],
                version: "0.4.0",
                upgrade: nil,
                windows: []
            ),
        ])
        var reconnectedNodes: [String] = []
        store.onNodeReconnected = { reconnectedNodes.append($0) }

        XCTAssertFalse(store.isAppSuspended)
        store.setAppSuspended(true)
        XCTAssertTrue(store.isAppSuspended)

        store.deferReattach(nodeId: "host-mbp")
        store.deferReattach(nodeId: "host-offline")
        XCTAssertTrue(reconnectedNodes.isEmpty, "deferred reattach must wait while suspended")

        store.setAppSuspended(false)
        XCTAssertFalse(store.isAppSuspended)
        // Only already-connected hosts fire immediately; disconnected hosts wait for transport reconnect.
        XCTAssertEqual(reconnectedNodes, ["host-mbp"])

        // Calling resume again is idempotent and must not re-fire drained reattach callbacks.
        store.setAppSuspended(false)
        XCTAssertEqual(reconnectedNodes, ["host-mbp"])
    }

    func testMarkDisconnectedClearsAttachStateWhilePreservingPendingAndFreshClaims() {
        let t0 = Date(timeIntervalSince1970: 7_000)

        // Case 1: Fresh unconfirmed claim right before unexpected socket death carries across reconnect.
        var state = TerminalControlClaimState()
        XCTAssertEqual(state.recordLocalViewport(cols: 140, rows: 45, now: t0), .none)
        _ = state.beginAttach(now: t0)
        _ = state.completeAttach(attachCols: 140, attachRows: 45, now: t0)
        state.recordRemoteResize(cols: 46, rows: 38, isSelfController: false)

        XCTAssertEqual(
            state.requestClaim(confirmedControllerOverride: false, now: t0.addingTimeInterval(1.0)),
            .sendResize(cols: 140, rows: 45, takeControl: true)
        )
        XCTAssertTrue(state.isAttached)

        state.markDisconnected()
        XCTAssertFalse(state.isAttached)
        XCTAssertFalse(state.isConfirmedController)
        XCTAssertFalse(state.pendingTakeControl)

        // Reconnecting within reconnectCarryWindow preserves `takeControl: true` via unconfirmedClaimDeadline.
        state.prepareReattach(explicitClaim: false, now: t0.addingTimeInterval(1.5))
        let carriedAttach = state.beginAttach(now: t0.addingTimeInterval(1.5))
        XCTAssertTrue(
            carriedAttach.takeControl,
            "markDisconnected() must preserve unconfirmedClaimDeadline so reconnect carries takeControl"
        )
        _ = state.completeAttach(attachCols: 140, attachRows: 45, now: t0.addingTimeInterval(1.55))
        state.recordRemoteResize(cols: 140, rows: 45, isSelfController: true)

        // Case 2: Confirmed controller receives a fresh click on a secretly dead socket, then
        // `markDisconnected()` clears `isConfirmedController`/`isAttached` while preserving deadline.
        XCTAssertEqual(
            state.requestClaim(confirmedControllerOverride: true, now: t0.addingTimeInterval(2.0)),
            .none
        )
        state.markDisconnected()
        XCTAssertFalse(state.isAttached)
        XCTAssertFalse(state.isConfirmedController)

        state.prepareReattach(explicitClaim: false, now: t0.addingTimeInterval(2.4))
        XCTAssertTrue(
            state.beginAttach(now: t0.addingTimeInterval(2.4)).takeControl,
            "fresh click before disconnect must carry across reconnect even if locally confirmed before death"
        )

        // Case 3: Deferred `pendingTakeControl` (before layout/attach completed) survives `markDisconnected()`.
        var deferred = TerminalControlClaimState()
        XCTAssertEqual(deferred.requestClaim(now: t0), .none)
        XCTAssertTrue(deferred.pendingTakeControl)
        deferred.markDisconnected()
        XCTAssertFalse(deferred.isAttached)
        XCTAssertFalse(deferred.isConfirmedController)
        XCTAssertTrue(deferred.pendingTakeControl, "markDisconnected() must preserve pendingTakeControl")

        XCTAssertEqual(deferred.recordLocalViewport(cols: 120, rows: 40, now: t0), .none)
        let deferredAttach = deferred.beginAttach(now: t0)
        XCTAssertEqual(deferredAttach.cols, 120)
        XCTAssertEqual(deferredAttach.rows, 40)
        XCTAssertTrue(deferredAttach.takeControl)

        // Case 4: `markDisconnected()` also clears `lastClaimSentAt` so immediate re-claim after
        // reconnect isn't suppressed by stale dedupe, while an expired carry window stays passive.
        var expired = TerminalControlClaimState()
        XCTAssertEqual(expired.recordLocalViewport(cols: 100, rows: 30, now: t0), .none)
        _ = expired.beginAttach(now: t0)
        _ = expired.completeAttach(attachCols: 100, attachRows: 30, now: t0)
        expired.recordRemoteResize(cols: 46, rows: 38, isSelfController: false)
        XCTAssertEqual(
            expired.requestClaim(confirmedControllerOverride: false, now: t0),
            .sendResize(cols: 100, rows: 30, takeControl: true)
        )
        expired.markDisconnected()
        // Reconnect AFTER carry window expires -> strictly passive, and immediate click claims right away.
        let afterWindow = t0.addingTimeInterval(TerminalControlClaimState.reconnectCarryWindow + 1.0)
        expired.prepareReattach(explicitClaim: false, now: afterWindow)
        XCTAssertFalse(expired.beginAttach(now: afterWindow).takeControl)
        XCTAssertEqual(expired.completeAttach(attachCols: 100, attachRows: 30, now: afterWindow), .none)
        XCTAssertEqual(
            expired.requestClaim(confirmedControllerOverride: false, now: afterWindow),
            .sendResize(cols: 100, rows: 30, takeControl: true)
        )
    }

    func testRollbackFailedSendAllowsImmediateRetryOfSameDimsAndClaim() {
        var state = TerminalControlClaimState()
        let t0 = Date(timeIntervalSince1970: 8_000)

        XCTAssertEqual(state.recordLocalViewport(cols: 140, rows: 45, now: t0), .none)
        _ = state.beginAttach(now: t0)
        _ = state.completeAttach(attachCols: 140, attachRows: 45, now: t0)
        state.recordRemoteResize(cols: 46, rows: 38, isSelfController: false)

        // 1. Failed claim send: dedupe would normally suppress immediate retry within 200ms.
        XCTAssertEqual(
            state.requestClaim(confirmedControllerOverride: false, now: t0),
            .sendResize(cols: 140, rows: 45, takeControl: true)
        )
        XCTAssertEqual(
            state.requestClaim(confirmedControllerOverride: false, now: t0.addingTimeInterval(0.01)),
            .none,
            "Sanity check: duplicate claim within dedupe window is suppressed before rollback"
        )

        state.rollbackFailedSend(cols: 140, rows: 45, wasClaim: true)
        XCTAssertEqual(state.lastSentDims, TerminalControlClaimState.Dimensions(cols: 0, rows: 0))
        XCTAssertEqual(
            state.requestClaim(confirmedControllerOverride: false, now: t0.addingTimeInterval(0.01)),
            .sendResize(cols: 140, rows: 45, takeControl: true),
            "rollbackFailedSend(wasClaim: true) must allow immediate retry of the same claim"
        )

        // 2. Failed passive resize send: rolling back allows immediate retry of identical dims.
        XCTAssertEqual(
            state.consumeDebouncedPassiveResize(cols: 120, rows: 40),
            .sendResize(cols: 120, rows: 40, takeControl: false)
        )
        XCTAssertEqual(state.consumeDebouncedPassiveResize(cols: 120, rows: 40), .none)

        state.rollbackFailedSend(cols: 120, rows: 40, wasClaim: false)
        XCTAssertEqual(
            state.consumeDebouncedPassiveResize(cols: 120, rows: 40),
            .sendResize(cols: 120, rows: 40, takeControl: false),
            "rollbackFailedSend(wasClaim: false) must allow immediate retry of the same passive dims"
        )

        // 3. Stale failure callback for older dims must NOT clobber newer `lastSentDims`.
        XCTAssertEqual(
            state.consumeDebouncedPassiveResize(cols: 150, rows: 50),
            .sendResize(cols: 150, rows: 50, takeControl: false)
        )
        state.rollbackFailedSend(cols: 120, rows: 40, wasClaim: false)
        XCTAssertEqual(state.lastSentDims, TerminalControlClaimState.Dimensions(cols: 150, rows: 50))
        XCTAssertEqual(state.consumeDebouncedPassiveResize(cols: 150, rows: 50), .none)
    }

    func testRequestExplicitResizeClaimTakesControlWhenAttachedAndDefersWhenDetached() {
        let t0 = Date(timeIntervalSince1970: 9_000)

        // Case 1: Active & attached while another device owns PTY -> immediately claims with new dims.
        var attached = TerminalControlClaimState()
        XCTAssertEqual(attached.recordLocalViewport(cols: 120, rows: 40, now: t0), .none)
        _ = attached.beginAttach(now: t0)
        _ = attached.completeAttach(attachCols: 120, attachRows: 40, now: t0)
        attached.recordRemoteResize(cols: 46, rows: 38, isSelfController: false)

        XCTAssertEqual(
            attached.requestExplicitResizeClaim(cols: 160, rows: 48, now: t0),
            .sendResize(cols: 160, rows: 48, takeControl: true)
        )
        XCTAssertEqual(attached.localDims, TerminalControlClaimState.Dimensions(cols: 160, rows: 48))
        XCTAssertTrue(attached.hasMeasuredViewport)

        // Rapid identical explicit resize within dedupeInterval coalesces to .none.
        XCTAssertEqual(
            attached.requestExplicitResizeClaim(cols: 160, rows: 48, now: t0.addingTimeInterval(0.05)),
            .none
        )

        // Once confirmed at 160x48, repeating identical 160x48 is a no-op, while new dims still send.
        attached.recordRemoteResize(cols: 160, rows: 48, isSelfController: true)
        XCTAssertEqual(
            attached.requestExplicitResizeClaim(cols: 160, rows: 48, now: t0.addingTimeInterval(1.0)),
            .none
        )
        XCTAssertEqual(
            attached.requestExplicitResizeClaim(cols: 172, rows: 52, now: t0.addingTimeInterval(1.1)),
            .sendResize(cols: 172, rows: 52, takeControl: true)
        )

        // Case 2: Detached -> updates localDims and defers via `pendingTakeControl` until attach.
        var detached = TerminalControlClaimState()
        XCTAssertEqual(
            detached.requestExplicitResizeClaim(cols: 132, rows: 44, now: t0),
            .none
        )
        XCTAssertTrue(detached.hasMeasuredViewport)
        XCTAssertEqual(detached.localDims, TerminalControlClaimState.Dimensions(cols: 132, rows: 44))
        XCTAssertTrue(detached.pendingTakeControl)

        let attach = detached.beginAttach(now: t0.addingTimeInterval(0.1))
        XCTAssertEqual(attach.cols, 132)
        XCTAssertEqual(attach.rows, 44)
        XCTAssertTrue(attach.takeControl)

        // Case 3: Inactive in UI -> records localDims but NEVER claims or arms pendingTakeControl.
        var inactive = TerminalControlClaimState()
        inactive.setActiveInUI(false)
        XCTAssertEqual(
            inactive.requestExplicitResizeClaim(cols: 150, rows: 42, now: t0),
            .none
        )
        XCTAssertEqual(inactive.localDims, TerminalControlClaimState.Dimensions(cols: 150, rows: 42))
        XCTAssertFalse(inactive.pendingTakeControl)
    }

    @MainActor
    func testFleetStoreResizeTerminalInvokesOnFailureWhenSuspendedOrUnattached() async {
        let store = FleetStore()

        // 1. Suspended -> invokes `onFailure` synchronously without touching transport.
        store.setAppSuspended(true)
        var suspendedFailureCount = 0
        store.resizeTerminal(
            streamToken: 42,
            cols: 100,
            rows: 30,
            takeControl: true,
            onFailure: { suspendedFailureCount += 1 }
        )
        XCTAssertEqual(suspendedFailureCount, 1, "Suspended resizeTerminal must invoke onFailure")

        // 2. Active/unsuspended with unknown/unattached streamToken -> invokes `onFailure` asynchronously.
        store.setAppSuspended(false)
        let failureExpectation = expectation(description: "resizeTerminal invokes onFailure for unattached token")
        store.resizeTerminal(
            streamToken: 999_999_123,
            cols: 100,
            rows: 30,
            takeControl: true,
            onFailure: { failureExpectation.fulfill() }
        )
        await fulfillment(of: [failureExpectation], timeout: 3.0)
    }
}
