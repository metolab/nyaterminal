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
            ("Mode 2048 in-band resize report", "\u{1B}[48;30;120;600;960t"),
            ("OSC 11 background color reply BEL", "\u{1B}]11;rgb:1c1c/1e1e/2222\u{07}"),
            ("OSC 10 foreground color reply ST", "\u{1B}]10;rgb:d8d8/dada/dddd\u{1B}\\"),
            ("OSC 4 palette reply", "\u{1B}]4;0;rgb:0000/0000/0000\u{1B}\\"),
            ("OSC 52 clipboard reply", "\u{1B}]52;c;aGVsbG8=\u{07}"),
            ("OSC 7501 probe reply", "\u{1B}]7501;v=1;caps=notify\u{1B}\\"),
            ("XTVERSION DCS reply", "\u{1B}P>|ghostty 1.2.0\u{1B}\\"),
            ("XTGETTCAP DCS reply", "\u{1B}P1+r544E=787465726D\u{1B}\\"),
            ("DECRQSS DCS reply", "\u{1B}P1$r0m\u{1B}\\"),
            ("Kitty graphics APC reply", "\u{1B}_Gi=31;OK\u{1B}\\"),
            ("SGR passive mouse hover (no button)", "\u{1B}[<35;12;8M"),
            ("SGR passive hover with Shift modifier", "\u{1B}[<39;12;8M"),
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

    func testGenuineUserInputAlwaysClaimsOwnership() {
        let userSamples: [(String, String)] = [
            ("Plain ASCII char", "a"),
            ("Return key", "\r"),
            ("Ctrl+C", "\u{03}"),
            ("Escape key", "\u{1B}"),
            ("Arrow Up", "\u{1B}[A"),
            ("Arrow Down", "\u{1B}[B"),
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
}
