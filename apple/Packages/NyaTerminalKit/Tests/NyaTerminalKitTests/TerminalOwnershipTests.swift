import Foundation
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

        // Local daemon unix socket: local client identity uses `<host>-local-<pid>`
        XCTAssertTrue(
            GhosttyWindowSession.controllerMatchesSelf(
                controller: "lyn-mac-local-12345",
                nodeId: "local",
                localNodeId: "mac-client-abc"
            )
        )
        // Remote iPhone controlling Mac's local daemon should NOT match local Mac as self
        XCTAssertFalse(
            GhosttyWindowSession.controllerMatchesSelf(
                controller: "ios-iphone-999",
                nodeId: "local",
                localNodeId: "mac-client-abc"
            )
        )
        // Nil / empty controller never matches
        XCTAssertFalse(
            GhosttyWindowSession.controllerMatchesSelf(
                controller: nil,
                nodeId: "local",
                localNodeId: "mac-client-abc"
            )
        )
    }
}
