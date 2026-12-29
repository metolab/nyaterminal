import CoreGraphics
import Foundation
import GhosttyTerminal
import os
import XCTest
@testable import NyaTerminalUI

#if canImport(UIKit)
import GhosttyKit
import UIKit
#endif

@MainActor
final class IOSComposeAndHeightHoldTests: XCTestCase {
    // MARK: - SteadyHeight (Requirement 2: Terminal never resizes; translates upward)

    func testSteadyHeightTranslatesUpwardWithoutResizingAcrossKeyboardAndNewlines() {
        var steady = SteadyHeight()
        let rest = CGRect(x: 0, y: 0, width: 390, height: 650)

        // At rest, terminal fills container and records resting size.
        XCTAssertEqual(steady.frame(in: rest, holding: false), rest)
        XCTAssertEqual(steady.kept, rest.size)

        // Keyboard opens -> container shrinks to 310pt.
        let withKeyboard = CGRect(x: 0, y: 0, width: 390, height: 310)
        let frameWithKeyboard = steady.frame(in: withKeyboard, holding: true)
        XCTAssertEqual(frameWithKeyboard.size, rest.size, "Terminal size must remain identical when keyboard opens")
        XCTAssertEqual(frameWithKeyboard.maxY, withKeyboard.maxY, "Bottom rows stay flush above the keyboard/compose bar")
        XCTAssertEqual(frameWithKeyboard.minY, -340, "Top rows translate upward past the top edge")

        // Compose box grows line by line on newlines (2..6 lines).
        for shrunkHeight in stride(from: 288.0, through: 178.0, by: -22.0) {
            let newlineBounds = CGRect(x: 0, y: 0, width: 390, height: shrunkHeight)
            let frame = steady.frame(in: newlineBounds, holding: true)
            XCTAssertEqual(frame.size, rest.size, "Newlines in compose box must never resize terminal")
            XCTAssertEqual(frame.maxY, newlineBounds.maxY)
            XCTAssertEqual(frame.minY, shrunkHeight - rest.height)
        }

        // Expanded compose box shrinks terminal container to 0pt height.
        let expandedBounds = CGRect(x: 0, y: 0, width: 390, height: 0)
        let frameExpanded = steady.frame(in: expandedBounds, holding: true)
        XCTAssertEqual(frameExpanded.size, rest.size, "Expanded compose box must never resize terminal")
        XCTAssertEqual(frameExpanded.minY, -rest.height)
        XCTAssertEqual(frameExpanded.maxY, 0)

        // Release hold -> container fills normally again.
        XCTAssertEqual(steady.frame(in: rest, holding: false), rest)
    }

    func testSteadyHeightCursorAwareMinimumShiftKeepsTopCursorVisible() {
        var steady = SteadyHeight()
        let rest = CGRect(x: 0, y: 0, width: 390, height: 650)
        XCTAssertEqual(steady.frame(in: rest, holding: false), rest)

        let withKeyboard = CGRect(x: 0, y: 0, width: 390, height: 310)

        // 1. Cursor near top (row 0, bottomY = 20) -> needs 0 shift so prompt stays visible!
        let topCursor = steady.frame(in: withKeyboard, holding: true, cursorBottomY: 20)
        XCTAssertEqual(topCursor.size, rest.size)
        XCTAssertEqual(topCursor.minY, 0, "Top prompt must remain visible at top when cursor fits above keyboard")

        // 2. Cursor in middle (bottomY = 400) -> minimal shift of 90pt keeps cursor right above keyboard.
        let midCursor = steady.frame(in: withKeyboard, holding: true, cursorBottomY: 400)
        XCTAssertEqual(midCursor.size, rest.size)
        XCTAssertEqual(midCursor.minY, -90)

        // 3. Cursor past resting height (bottomY = 700) -> clamped to maxShift (340pt, flush bottom).
        let bottomCursor = steady.frame(in: withKeyboard, holding: true, cursorBottomY: 700)
        XCTAssertEqual(bottomCursor.size, rest.size)
        XCTAssertEqual(bottomCursor.minY, -340)
        XCTAssertEqual(bottomCursor.maxY, withKeyboard.maxY)

        // 4. Nil cursorBottomY keeps default bottom-anchored behavior.
        let nilCursor = steady.frame(in: withKeyboard, holding: true, cursorBottomY: nil)
        XCTAssertEqual(nilCursor.size, rest.size)
        XCTAssertEqual(nilCursor.maxY, withKeyboard.maxY)
    }

    func testSteadyHeightHandlesRotationMoreRoomAndZeroInitialBounds() {
        var steady = SteadyHeight()

        // Zero initial bounds must not poison `kept`.
        XCTAssertEqual(steady.frame(in: .zero, holding: false), .zero)
        XCTAssertNil(steady.kept)

        let rest = CGRect(x: 0, y: 0, width: 390, height: 600)
        XCTAssertEqual(steady.frame(in: rest, holding: false), rest)

        // Rotation changes width -> fills new bounds immediately.
        let landscape = CGRect(x: 0, y: 0, width: 844, height: 220)
        XCTAssertEqual(steady.frame(in: landscape, holding: true), landscape)

        // Taller container than kept -> fills container.
        let taller = CGRect(x: 0, y: 0, width: 390, height: 700)
        XCTAssertEqual(steady.frame(in: taller, holding: true), taller)
    }

    func testSteadyHeightRespectsHalfPointWidthEpsilon() {
        var steady = SteadyHeight()
        let rest = CGRect(x: 0, y: 0, width: 390.0, height: 650.0)
        XCTAssertEqual(steady.frame(in: rest, holding: false), rest)

        // Subpixel / fractional scale width jitter within 0.5pt keeps the held height.
        let jitterPlus = CGRect(x: 0, y: 0, width: 390.33, height: 310.0)
        let heldPlus = steady.frame(in: jitterPlus, holding: true)
        XCTAssertEqual(heldPlus.height, 650.0, accuracy: 0.001)
        XCTAssertEqual(heldPlus.width, 390.33, accuracy: 0.001)
        XCTAssertEqual(heldPlus.minY, -340.0, accuracy: 0.001)

        let jitterMinus = CGRect(x: 0, y: 0, width: 389.67, height: 310.0)
        let heldMinus = steady.frame(in: jitterMinus, holding: true)
        XCTAssertEqual(heldMinus.height, 650.0, accuracy: 0.001)
        XCTAssertEqual(heldMinus.width, 389.67, accuracy: 0.001)

        // Exact 0.5pt boundary still holds.
        let exactBoundary = CGRect(x: 0, y: 0, width: 390.5, height: 310.0)
        XCTAssertEqual(steady.frame(in: exactBoundary, holding: true).height, 650.0, accuracy: 0.001)

        // Strictly greater than 0.5pt width delta drops hold.
        let overBoundary = CGRect(x: 0, y: 0, width: 390.51, height: 310.0)
        XCTAssertEqual(steady.frame(in: overBoundary, holding: true), overBoundary)

        // Rotation (390.0 -> 844.0) drops hold immediately.
        let rotated = CGRect(x: 0, y: 0, width: 844.0, height: 220.0)
        XCTAssertEqual(steady.frame(in: rotated, holding: true), rotated)

        // Seeded `kept` also honors 0.5pt width epsilon and ignores zero sizes.
        var seeded = SteadyHeight()
        seeded.seedKept(.zero)
        XCTAssertNil(seeded.kept)
        seeded.seedKept(CGSize(width: 390.0, height: 650.0))
        let seededFrame = seeded.frame(in: CGRect(x: 0, y: 0, width: 390.33, height: 310.0), holding: true)
        XCTAssertEqual(seededFrame.height, 650.0, accuracy: 0.001)
    }

    // MARK: - KeyboardReturn

    func testKeyboardReturnGraceWindow() {
        var state = KeyboardReturn()
        let now = ContinuousClock.Instant.now
        XCTAssertFalse(state.holdsTap(at: now))

        state.cameBack(hasKeyboard: false, at: now)
        XCTAssertFalse(state.holdsTap(at: now + .milliseconds(100)))

        state.cameBack(hasKeyboard: true, at: now)
        XCTAssertTrue(state.holdsTap(at: now + KeyboardReturn.window - .milliseconds(1)))
        XCTAssertFalse(state.holdsTap(at: now + KeyboardReturn.window))
    }

    // MARK: - TerminalCompose Rules

    func testTerminalComposeActionRoutingAndSanitization() {
        // Short trimmed single line goes as keys (so /compact, !cmd, @file work in agents).
        XCTAssertEqual(TerminalCompose.action(for: "\n  /compact  \n\n"), .keys("/compact"))

        // Multiline goes as paste.
        XCTAssertEqual(
            TerminalCompose.action(for: "first line\nsecond line\r\nthird"),
            .paste("first line\nsecond line\r\nthird")
        )

        // Tab goes as paste (prevents unwanted shell completion).
        XCTAssertEqual(TerminalCompose.action(for: "a\tb"), .paste("a\tb"))

        // Length boundary at typedLimit (800).
        let atLimit = String(repeating: "长", count: TerminalCompose.typedLimit)
        let overLimit = String(repeating: "长", count: TerminalCompose.typedLimit + 1)
        XCTAssertEqual(TerminalCompose.action(for: atLimit), .keys(atLimit))
        XCTAssertEqual(TerminalCompose.action(for: overLimit), .paste(overLimit))

        // Control chars (ESC, DEL, C0/C1) stripped cleanly.
        XCTAssertEqual(TerminalCompose.action(for: "a\u{1B}[31mb\u{7F}c\u{0F}"), .keys("a[31mbc"))

        // Empty / whitespace / control-only drafts send nothing.
        XCTAssertNil(TerminalCompose.action(for: " \n\t \n"))
        XCTAssertNil(TerminalCompose.action(for: "\u{1B}\u{1B}"))
        XCTAssertFalse(TerminalCompose.hasText("  \n"))
        XCTAssertTrue(TerminalCompose.hasText(" 你好 "))
    }

    func testTerminalComposeCollapsedRestingPreview() {
        let multi = TerminalCompose.collapsed("第一行内容\n第二行内容\n第三行内容")
        XCTAssertEqual(multi.first, "第一行内容")
        XCTAssertEqual(multi.more, 2)

        let single = TerminalCompose.collapsed("\n\n  fix the test  \n\n")
        XCTAssertEqual(single.first, "fix the test")
        XCTAssertEqual(single.more, 0)

        let empty = TerminalCompose.collapsed(" \n ")
        XCTAssertEqual(empty.first, "")
        XCTAssertEqual(empty.more, 0)
    }

    func testTerminalComposeKeyFallbackBytes() {
        XCTAssertEqual(TerminalComposeKey.escape.bytes, Data([0x1B]))
        XCTAssertEqual(TerminalComposeKey.backTab.bytes, Data("\u{1B}[Z".utf8))
        XCTAssertEqual(TerminalComposeKey.interrupt.bytes, Data([0x03]))
        XCTAssertEqual(TerminalComposeKey.up.bytes, Data("\u{1B}[A".utf8))
        XCTAssertEqual(TerminalComposeKey.down.bytes, Data("\u{1B}[B".utf8))
        XCTAssertEqual(TerminalComposeKey.right.bytes, Data("\u{1B}[C".utf8))
        XCTAssertEqual(TerminalComposeKey.left.bytes, Data("\u{1B}[D".utf8))
        XCTAssertEqual(TerminalComposeKey.enter.bytes, Data([0x0D]))
    }

    // MARK: - iOS UIKit Integration Tests (Requirements 2, 3, 4)

    #if canImport(UIKit)
    func testTerminalHeightHoldStateTransitionsAndHandoff() {
        var wanted = true
        let hold = TerminalHeightHold { wanted }
        XCTAssertFalse(hold.isOn)

        // Compose box holds immediately.
        hold.beganCompose("box")
        XCTAssertTrue(hold.isOn)

        // Handoff from compose box to terminal surface never drops hold.
        hold.beganSurface("surface")
        hold.endedCompose("box")
        XCTAssertTrue(hold.isOn)

        // With hardware keyboard attached (wanted == false), direct surface focus doesn't hold,
        // while compose box editing STILL holds so multiline compose growth never resizes terminal.
        wanted = false
        XCTAssertFalse(hold.isOn)
        hold.beganCompose("box")
        XCTAssertTrue(hold.isOn)
        hold.endedCompose("box")
        XCTAssertFalse(hold.isOn)

        // Clean end.
        wanted = true
        hold.endedSurface("surface")
        XCTAssertFalse(hold.isOn)
    }

    func testHostContainerKeepsGhosttySurfaceSizeUnchangedWhenComposeOpensAndWrapsLines() {
        let resizeEvents = OSAllocatedUnfairLock<[(UInt16, UInt16)]>(initialState: [])
        let memSession = InMemoryTerminalSession(
            write: { _ in },
            resize: { viewport in
                resizeEvents.withLock { $0.append((UInt16(clamping: viewport.columns), UInt16(clamping: viewport.rows))) }
            },
            suppressesPixelOnlyResizes: true
        )

        let hold = TerminalHeightHold { true }
        let container = IOSTerminalHostContainerView(hold: hold)
        container.frame = CGRect(x: 0, y: 0, width: 390, height: 650)

        let terminalView = NyaIOSTerminalView(frame: .zero)
        terminalView.heightHold = hold
        terminalView.controller = SharedGhosttyController.shared.controller
        terminalView.configuration = TerminalSurfaceOptions(backend: .inMemory(memSession))
        container.hostForTesting(terminalView)

        let composeView = ComposeUITextView(frame: CGRect(x: 0, y: 650, width: 390, height: 44))
        composeView.heightHold = hold

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let vc = UIViewController()
        vc.view.addSubview(container)
        vc.view.addSubview(composeView)
        window.rootViewController = vc
        window.makeKeyAndVisible()
        container.setNeedsLayout()
        container.layoutIfNeeded()

        // Wait briefly for Ghostty's initial viewport measurement to settle.
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            if !resizeEvents.withLock({ $0 }).isEmpty { break }
        }
        XCTAssertEqual(terminalView.frame, CGRect(x: 0, y: 0, width: 390, height: 650))
        XCTAssertFalse(container.clipsToBounds)

        let initialResizeCount = resizeEvents.withLock { $0.count }
        XCTAssertGreaterThan(initialResizeCount, 0, "Ghostty should have measured initial resting grid")

        // Tap into compose box -> becomeFirstResponder locks TerminalHeightHold BEFORE layout shrinks.
        XCTAssertTrue(composeView.becomeFirstResponder())
        XCTAssertTrue(hold.isOn)

        // Case 1: Fresh terminal with cursor at row 0 -> shrinking container keeps full resting size
        // AND keeps top prompt visible (minY == 0 while container is taller than cursorBottomY).
        for height in [320.0, 298.0, 276.0, 254.0, 232.0, 210.0] {
            container.frame = CGRect(x: 0, y: 0, width: 390, height: height)
            container.layoutIfNeeded()
            XCTAssertEqual(
                terminalView.frame.size,
                CGSize(width: 390, height: 650),
                "Terminal surface size MUST NOT change at container height \(height)"
            )
            XCTAssertEqual(
                terminalView.frame.minY,
                0,
                accuracy: 0.5,
                "Top cursor prompt must stay visible instead of scrolling off-screen"
            )
            XCTAssertTrue(container.clipsToBounds, "Container must clip bottom overflow")
        }

        // Case 2: Move cursor to the bottom row of the terminal -> shrinking container shifts upward
        // so the bottom cursor row stays visible right above the compose bar / keyboard.
        memSession.receive(Data(String(repeating: "line\r\n", count: 80).utf8))
        _ = memSession.waitForPendingOutput()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        for height in [320.0, 254.0, 210.0, 0.0] {
            container.frame = CGRect(x: 0, y: 0, width: 390, height: height)
            container.layoutIfNeeded()
            XCTAssertEqual(
                terminalView.frame.size,
                CGSize(width: 390, height: 650),
                "Terminal surface size MUST NOT change at container height \(height)"
            )
            XCTAssertLessThan(
                terminalView.frame.minY,
                0,
                "Bottom cursor must translate upward when container shrinks to \(height)"
            )
            XCTAssertTrue(container.clipsToBounds, "Container must clip translated top portion")
        }

        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertEqual(
            resizeEvents.withLock { $0.count },
            initialResizeCount,
            "Ghostty PTY grid must NEVER receive a resize event while compose/keyboard is open"
        )

        // Dismiss compose box -> container returns to resting height, frame returns to origin (0, 0).
        XCTAssertTrue(composeView.resignFirstResponder())
        container.frame = CGRect(x: 0, y: 0, width: 390, height: 650)
        container.layoutIfNeeded()
        XCTAssertEqual(terminalView.frame, CGRect(x: 0, y: 0, width: 390, height: 650))
        XCTAssertFalse(container.clipsToBounds)
    }

    func testTapOnTerminalNeverBringsUpKeyboardOnlyFocusForTypingDoes() {
        let hold = TerminalHeightHold { true }
        let terminalView = NyaIOSTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        terminalView.heightHold = hold
        terminalView.inputAccessoryItems = [.esc, .ctrl, .alt, .tab]

        var interactionCount = 0
        var directFocusHistory: [Bool] = []
        var composeRequested = 0
        terminalView.onUserInteraction = { interactionCount += 1 }
        terminalView.onDirectFocusChanged = { directFocusHistory.append($0) }
        terminalView.onRequestCompose = { composeRequested += 1 }

        let composeView = ComposeUITextView(frame: CGRect(x: 0, y: 600, width: 390, height: 44))
        composeView.heightHold = hold

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let vc = UIViewController()
        vc.view.addSubview(terminalView)
        vc.view.addSubview(composeView)
        window.rootViewController = vc
        window.makeKeyAndVisible()
        vc.view.layoutIfNeeded()

        // 1. Tap on terminal at rest -> NEVER becomes first responder (no keyboard pops up!).
        terminalView.toggleSoftwareKeyboard()
        XCTAssertFalse(terminalView.isFirstResponder, "Tap on terminal must NOT bring up the keyboard")
        XCTAssertFalse(composeView.isFirstResponder)
        XCTAssertEqual(interactionCount, 1)

        // 2. Focus compose box, then tap terminal -> dismisses compose keyboard without focusing terminal.
        XCTAssertTrue(composeView.becomeFirstResponder())
        XCTAssertTrue(composeView.isFirstResponder)
        terminalView.toggleSoftwareKeyboard()
        XCTAssertFalse(composeView.isFirstResponder, "Tap on terminal should dismiss compose keyboard")
        XCTAssertFalse(terminalView.isFirstResponder, "Tap on terminal must NOT focus terminal keyboard")

        // 3. Explicit keyboard button (`focusForTyping()`) grants direct keyboard focus and exposes
        //    legacy Paste + Switch-to-Compose accessory buttons.
        XCTAssertTrue(terminalView.focusForTyping())
        XCTAssertTrue(terminalView.isFirstResponder)
        XCTAssertEqual(directFocusHistory.last, true)

        let accessory = terminalView.inputAccessoryView
        XCTAssertNotNil(accessory, "Direct terminal keyboard must provide wrapped accessory bar")
        let allButtons = Self.allDescendants(of: accessory).compactMap { $0 as? UIButton }
        let ids = Set(allButtons.compactMap(\.accessibilityIdentifier))
        XCTAssertTrue(ids.contains("terminal.bar.paste"), "Accessory bar must include smart Paste button")
        XCTAssertTrue(ids.contains("terminal.bar.compose"), "Accessory bar must include Compose (✎) button")

        // Triggering the compose button on the accessory bar calls onRequestCompose.
        if let composeBtn = allButtons.first(where: { $0.accessibilityIdentifier == "terminal.bar.compose" }) {
            composeBtn.sendActions(for: .primaryActionTriggered)
            XCTAssertEqual(composeRequested, 1)
        }

        // 4. Tap on terminal while direct keyboard is open -> dismisses it; second tap stays dismissed.
        terminalView.toggleSoftwareKeyboard()
        XCTAssertFalse(terminalView.isFirstResponder)
        XCTAssertEqual(directFocusHistory.last, false)

        terminalView.toggleSoftwareKeyboard()
        XCTAssertFalse(terminalView.isFirstResponder, "Second tap on terminal must still NEVER pop up keyboard")
    }

    func testComposeKeysEncodeThroughGhosttySurface() {
        let writtenBox = OSAllocatedUnfairLock<[Data]>(initialState: [])
        let memSession = InMemoryTerminalSession(
            write: { data in
                guard TerminalInputClassifier.isGenuineUserInput(data) else { return }
                writtenBox.withLock { $0.append(data) }
            },
            resize: { _ in },
            suppressesPixelOnlyResizes: true
        )

        let view = NyaIOSTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        view.controller = SharedGhosttyController.shared.controller
        view.configuration = TerminalSurfaceOptions(backend: .inMemory(memSession))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        let vc = UIViewController()
        vc.view.addSubview(view)
        window.rootViewController = vc
        window.makeKeyAndVisible()
        vc.view.layoutIfNeeded()

        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            if view.surface != nil { break }
        }
        XCTAssertNotNil(view.surface)

        for key in TerminalComposeKey.allCases {
            writtenBox.withLock { $0.removeAll() }
            XCTAssertTrue(view.sendKey(key.keyPress), "sendKey failed for \(key)")
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let sent = writtenBox.withLock { $0.reduce(Data(), +) }
            XCTAssertEqual(sent, key.bytes, "Unexpected encoded bytes for \(key)")
        }

        // Verify multiline compose paste under DECSET ?2004 wraps cleanly in bracketed paste.
        memSession.receive(Data("\u{1B}[?2004h".utf8))
        memSession.waitForPendingOutput()
        writtenBox.withLock { $0.removeAll() }
        XCTAssertTrue(view.paste(text: "line1\nline2"))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let pasted = String(decoding: writtenBox.withLock { $0.reduce(Data(), +) }, as: UTF8.self)
        XCTAssertTrue(pasted.hasPrefix("\u{1B}[200~"), "Multiline paste should open bracketed paste: \(pasted.debugDescription)")
        XCTAssertTrue(pasted.hasSuffix("\u{1B}[201~"), "Multiline paste should close bracketed paste: \(pasted.debugDescription)")
        XCTAssertTrue(pasted.contains("line1") && pasted.contains("line2"))
    }

    func testMouseClickSendsSGRMouseEventWithoutOpeningKeyboard() {
        let writtenBox = OSAllocatedUnfairLock<[Data]>(initialState: [])
        let memSession = InMemoryTerminalSession(
            write: { data in
                guard TerminalInputClassifier.isGenuineUserInput(data) else { return }
                writtenBox.withLock { $0.append(data) }
            },
            resize: { _ in },
            suppressesPixelOnlyResizes: true
        )

        let view = NyaIOSTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        view.controller = SharedGhosttyController.shared.controller
        view.configuration = TerminalSurfaceOptions(backend: .inMemory(memSession))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        let vc = UIViewController()
        vc.view.addSubview(view)
        window.rootViewController = vc
        window.makeKeyAndVisible()
        vc.view.layoutIfNeeded()

        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            if view.surface != nil { break }
        }
        guard let surface = view.surface else {
            XCTFail("Ghostty surface did not materialize")
            return
        }

        // Enable X10+SGR mouse reporting (?1000h ?1006h), as tmux / vim / Claude Code do.
        memSession.receive(Data("\u{1B}[?1000h\u{1B}[?1006h".utf8))
        memSession.waitForPendingOutput()
        writtenBox.withLock { $0.removeAll() }

        XCTAssertTrue(surface.isMouseCaptured, "Surface should report mouse capture enabled")

        // Simulate the exact tap path UITerminalView runs: mouse pos + left press + left release,
        // followed by toggleSoftwareKeyboard().
        surface.sendMousePos(x: 60, y: 60, modifiers: [])
        surface.sendMouseButton(state: GHOSTTY_MOUSE_PRESS, button: GHOSTTY_MOUSE_LEFT, modifiers: [])
        surface.sendMouseButton(state: GHOSTTY_MOUSE_RELEASE, button: GHOSTTY_MOUSE_LEFT, modifiers: [])
        view.toggleSoftwareKeyboard()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let clickPayload = String(decoding: writtenBox.withLock { $0.reduce(Data(), +) }, as: UTF8.self)
        XCTAssertTrue(clickPayload.contains("\u{1B}[<0;"), "Tap must send SGR left mouse press/release: \(clickPayload.debugDescription)")
        XCTAssertTrue(clickPayload.contains("M") && clickPayload.contains("m"), "Tap must include both press (M) and release (m): \(clickPayload.debugDescription)")
        XCTAssertFalse(view.isFirstResponder, "Tap must NOT pop up the software keyboard")
    }

    func testSharedKeptHeightByWidthInitializesNewContainerAtRestingHeightWhileHoldIsOn() {
        let hold = TerminalHeightHold { true }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let vc = UIViewController()
        window.rootViewController = vc
        window.makeKeyAndVisible()

        // 1. First container lays out at rest (390x650), recording shared resting height on `hold`.
        let container1 = IOSTerminalHostContainerView(hold: hold)
        container1.frame = CGRect(x: 0, y: 0, width: 390.0, height: 650.0)
        let view1 = UIView(frame: .zero)
        container1.hostForTesting(view1)
        vc.view.addSubview(container1)
        container1.layoutIfNeeded()

        XCTAssertFalse(hold.isOn)
        XCTAssertEqual(view1.frame, CGRect(x: 0, y: 0, width: 390.0, height: 650.0))
        XCTAssertEqual(hold.keptHeight(forWidth: 390.0) ?? -1, 650.0, accuracy: 0.001)
        XCTAssertEqual(hold.keptHeight(forWidth: 390.33) ?? -1, 650.0, accuracy: 0.001)
        XCTAssertNil(hold.keptHeight(forWidth: 844.0))

        // 2. Engage height hold (keyboard/compose open).
        hold.beganCompose("compose")
        XCTAssertTrue(hold.isOn)

        // 3. Mount a brand-new container + `.zero`-frame view at keyboard-shrunk bounds (with
        //    subpixel width jitter 390.33pt): `hostForTesting` / `initialFrame` must seed from
        //    `hold.keptHeight(forWidth:)` instead of shrinking to 310pt!
        let container2 = IOSTerminalHostContainerView(hold: hold)
        container2.frame = CGRect(x: 0, y: 0, width: 390.33, height: 310.0)
        let view2 = UIView(frame: .zero)
        container2.hostForTesting(view2)

        XCTAssertEqual(
            view2.frame.height,
            650.0,
            accuracy: 0.001,
            "Brand-new view mounted while hold.isOn must initialize with shared resting height"
        )
        XCTAssertEqual(view2.frame.width, 390.33, accuracy: 0.001)
        XCTAssertEqual(view2.frame.maxY, 310.0, accuracy: 0.001)
        XCTAssertTrue(container2.clipsToBounds)

        vc.view.addSubview(container2)
        container2.layoutIfNeeded()
        XCTAssertEqual(view2.frame.height, 650.0, accuracy: 0.001)
        XCTAssertEqual(view2.frame.maxY, 310.0, accuracy: 0.001)
        XCTAssertTrue(container2.clipsToBounds)

        // 4. Also verify a container created at `.zero` bounds (like SwiftUI `makeUIView`) that
        //    receives keyboard-shrunk bounds on its very first `layoutSubviews` pass while held.
        let container3 = IOSTerminalHostContainerView(hold: hold)
        let view3 = UIView(frame: .zero)
        container3.hostForTesting(view3)
        vc.view.addSubview(container3)
        container3.frame = CGRect(x: 0, y: 0, width: 390.0, height: 310.0)
        container3.layoutIfNeeded()
        XCTAssertEqual(view3.frame.height, 650.0, accuracy: 0.001)
        XCTAssertEqual(view3.frame.minY, -340.0, accuracy: 0.001)
        XCTAssertTrue(container3.clipsToBounds)

        // 5. Releasing hold and restoring container bounds returns view2 to exact bounds unclipped.
        hold.endedCompose("compose")
        XCTAssertFalse(hold.isOn)
        container2.frame = CGRect(x: 0, y: 0, width: 390.0, height: 650.0)
        container2.layoutIfNeeded()
        XCTAssertEqual(view2.frame, CGRect(x: 0, y: 0, width: 390.0, height: 650.0))
        XCTAssertFalse(container2.clipsToBounds)
    }

    func testBecomeFirstResponderDoesNotFireUserInteractionWhileFocusForTypingDoes() {
        let hold = TerminalHeightHold { true }
        let terminalView = NyaIOSTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        terminalView.heightHold = hold

        var interactionCount = 0
        var directFocusHistory: [Bool] = []
        terminalView.onUserInteraction = { interactionCount += 1 }
        terminalView.onDirectFocusChanged = { directFocusHistory.append($0) }

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let vc = UIViewController()
        let hostA = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        let hostB = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        vc.view.addSubview(hostA)
        vc.view.addSubview(hostB)
        hostA.addSubview(terminalView)
        window.rootViewController = vc
        window.makeKeyAndVisible()
        vc.view.layoutIfNeeded()

        // 1. Direct `becomeFirstResponder()` (as invoked during mount/reparenting) must NOT claim
        //    PTY control via `onUserInteraction`, though it still updates `onDirectFocusChanged`.
        XCTAssertTrue(terminalView.becomeFirstResponder())
        XCTAssertTrue(terminalView.isFirstResponder)
        XCTAssertEqual(directFocusHistory.last, true)
        XCTAssertEqual(
            interactionCount,
            0,
            "becomeFirstResponder() must NOT fire onUserInteraction"
        )

        // 2. Reparenting the view between host containers and re-becoming first responder also
        //    must NOT fire `onUserInteraction`.
        terminalView.removeFromSuperview()
        hostB.addSubview(terminalView)
        XCTAssertTrue(terminalView.becomeFirstResponder())
        XCTAssertTrue(terminalView.isFirstResponder)
        XCTAssertEqual(
            interactionCount,
            0,
            "Reparenting + becomeFirstResponder() must NOT fire onUserInteraction"
        )

        // 3. Resigning and invoking explicit `focusForTyping()` MUST fire `onUserInteraction`.
        XCTAssertTrue(terminalView.resignFirstResponder())
        XCTAssertFalse(terminalView.isFirstResponder)
        XCTAssertEqual(directFocusHistory.last, false)
        XCTAssertEqual(interactionCount, 0)

        XCTAssertTrue(terminalView.focusForTyping())
        XCTAssertTrue(terminalView.isFirstResponder)
        XCTAssertEqual(directFocusHistory.last, true)
        XCTAssertEqual(
            interactionCount,
            1,
            "Explicit focusForTyping() must fire onUserInteraction"
        )

        // 4. Calling `focusForTyping()` while unmounted (`window == nil`) returns false and does
        //    NOT fire `onUserInteraction`.
        terminalView.removeFromSuperview()
        XCTAssertNil(terminalView.window)
        XCTAssertFalse(terminalView.focusForTyping())
        XCTAssertEqual(interactionCount, 1)
    }

    private static func allDescendants(of view: UIView?) -> [UIView] {
        guard let view else { return [] }
        return view.subviews + view.subviews.flatMap { allDescendants(of: $0) }
    }
    #endif
}
