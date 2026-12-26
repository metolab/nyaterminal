import CoreGraphics
import Foundation
import GhosttyTerminal
@testable import NyaTerminalUI
import os
import XCTest

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

final class TerminalLinkDetectorTests: XCTestCase {
    func testSingleLinePlainURLAndPunctuationTrimming() {
        let lines = [
            "See (https://example.com/docs/intro).",
            "Wiki https://en.wikipedia.org/wiki/Swift_(language) ok",
        ]

        let m1 = TerminalLinkDetector.detectInViewportText(
            atColumn: 12,
            row: 0,
            columns: 60,
            viewportLines: lines
        )
        XCTAssertEqual(m1?.url, "https://example.com/docs/intro")
        XCTAssertEqual(m1?.spans, [TerminalCellSpan(row: 0, startColumn: 5, endColumn: 34)])

        // Outside the URL on the same row must return nil.
        XCTAssertNil(
            TerminalLinkDetector.detectInViewportText(
                atColumn: 1,
                row: 0,
                columns: 60,
                viewportLines: lines
            )
        )

        // Balanced parentheses inside Wikipedia URL must be preserved.
        let m2 = TerminalLinkDetector.detectInViewportText(
            atColumn: 20,
            row: 1,
            columns: 60,
            viewportLines: lines
        )
        XCTAssertEqual(m2?.url, "https://en.wikipedia.org/wiki/Swift_(language)")
        XCTAssertEqual(m2?.spans, [TerminalCellSpan(row: 1, startColumn: 5, endColumn: 50)])
    }

    func testThreeLineSoftWrappedPlainURLFromAnyRow() {
        // 40-column mobile viewport where a long URL wraps across rows 0, 1, and 2.
        let lines = [
            "go https://example.com/very/long/path/th",
            "at/wraps/across/three/lines/in/small/ter",
            "minal?foo=bar&baz=123 done",
        ]
        let expectedURL = "https://example.com/very/long/path/that/wraps/across/three/lines/in/small/terminal?foo=bar&baz=123"
        let expectedSpans = [
            TerminalCellSpan(row: 0, startColumn: 3, endColumn: 39),
            TerminalCellSpan(row: 1, startColumn: 0, endColumn: 39),
            TerminalCellSpan(row: 2, startColumn: 0, endColumn: 20),
        ]

        for (col, row) in [(5, 0), (10, 1), (4, 2)] {
            let match = TerminalLinkDetector.detectInViewportText(
                atColumn: col,
                row: row,
                columns: 40,
                viewportLines: lines
            )
            XCTAssertEqual(match?.url, expectedURL, "mismatch at (\(col), \(row))")
            XCTAssertEqual(match?.spans, expectedSpans, "spans mismatch at (\(col), \(row))")
        }
    }

    func testHardWrappedIndentedTUIURL() {
        // Simulates an Ink / Claude Code narrow-screen output with 2-space indent & 2-space right margin.
        let lines = [
            "  https://console.example.com/oauth/au  ",
            "  thorize?client_id=abc&state=xyz123    ",
            "  Press Enter to continue               ",
        ]
        let expectedURL = "https://console.example.com/oauth/authorize?client_id=abc&state=xyz123"
        let expectedSpans = [
            TerminalCellSpan(row: 0, startColumn: 2, endColumn: 37),
            TerminalCellSpan(row: 1, startColumn: 2, endColumn: 35),
        ]

        // Pressing on row 0 OR row 1 should resolve the full URL and highlight both lines cleanly.
        let m0 = TerminalLinkDetector.detectInViewportText(atColumn: 10, row: 0, columns: 40, viewportLines: lines)
        let m1 = TerminalLinkDetector.detectInViewportText(atColumn: 8, row: 1, columns: 40, viewportLines: lines)
        XCTAssertEqual(m0?.url, expectedURL)
        XCTAssertEqual(m0?.spans, expectedSpans)
        XCTAssertEqual(m1?.url, expectedURL)
        XCTAssertEqual(m1?.spans, expectedSpans)
    }

    func testHardWrappedBoxedPaneURLDoesNotIncludeBorders() {
        let lines = [
            "┌──────────────────────────────────────┐",
            "│ https://example.com/org/repo/pull/12 │",
            "│ 345/files#diff-9876                  │",
            "└──────────────────────────────────────┘",
        ]
        let expectedURL = "https://example.com/org/repo/pull/12345/files#diff-9876"
        let expectedSpans = [
            TerminalCellSpan(row: 1, startColumn: 2, endColumn: 37),
            TerminalCellSpan(row: 2, startColumn: 2, endColumn: 20),
        ]

        let match = TerminalLinkDetector.detectInViewportText(
            atColumn: 6,
            row: 2,
            columns: 40,
            viewportLines: lines
        )
        XCTAssertEqual(match?.url, expectedURL)
        XCTAssertEqual(match?.spans, expectedSpans)
    }

    func testCJKWideCharacterColumnAlignment() {
        // Each CJK char occupies 2 columns: "打开链接 " = 2+2+2+2+1 = 9 columns.
        let lines = [
            "打开链接 https://example.com/ok 测试",
        ]
        let match = TerminalLinkDetector.detectInViewportText(
            atColumn: 15,
            row: 0,
            columns: 50,
            viewportLines: lines
        )
        XCTAssertEqual(match?.url, "https://example.com/ok")
        XCTAssertEqual(match?.spans, [TerminalCellSpan(row: 0, startColumn: 9, endColumn: 30)])
    }

    func testUnrelatedAdjacentURLsAndBulletsDoNotMerge() {
        let lines = [
            "https://short.example.com",
            "https://second.example.com",
            "- list-item-text",
        ]
        let first = TerminalLinkDetector.detectInViewportText(atColumn: 5, row: 0, columns: 45, viewportLines: lines)
        let second = TerminalLinkDetector.detectInViewportText(atColumn: 5, row: 1, columns: 45, viewportLines: lines)
        XCTAssertEqual(first?.url, "https://short.example.com")
        XCTAssertEqual(first?.spans, [TerminalCellSpan(row: 0, startColumn: 0, endColumn: 24)])
        XCTAssertEqual(second?.url, "https://second.example.com")
        XCTAssertEqual(second?.spans, [TerminalCellSpan(row: 1, startColumn: 0, endColumn: 25)])
    }

    func testGhosttyOSC8MultiLineWrappedLabelPreservesTargetURI() {
        let lines = [
            "│ Click here to open the full document │",
            "│ ation portal                         │",
        ]
        let targetURI = "https://docs.example.com/guide"
        let match = TerminalLinkDetector.detect(
            atColumn: 6,
            row: 1,
            columns: 40,
            rows: 2,
            viewportLines: lines,
            probeGhosttyCell: { col, row in
                if row == 0 && (2...37).contains(col) { return targetURI }
                if row == 1 && (2...13).contains(col) { return targetURI }
                return nil
            }
        )
        XCTAssertEqual(match?.url, targetURI)
        XCTAssertEqual(match?.source, .ghostty)
        XCTAssertEqual(
            match?.spans,
            [
                TerminalCellSpan(row: 0, startColumn: 2, endColumn: 37),
                TerminalCellSpan(row: 1, startColumn: 2, endColumn: 13),
            ]
        )
    }

    func testGhosttyTruncatedHardWrappedPlainURLUpgradesToFullURL() {
        let lines = [
            "  https://console.example.com/oauth/au  ",
            "  thorize?client_id=abc&state=xyz123    ",
        ]
        // Ghostty only knows about row 0 because the TUI inserted a hard line break.
        let truncated = "https://console.example.com/oauth/au"
        let match = TerminalLinkDetector.detect(
            atColumn: 10,
            row: 0,
            columns: 40,
            rows: 2,
            viewportLines: lines,
            probeGhosttyCell: { col, row in
                (row == 0 && (2...37).contains(col)) ? truncated : nil
            }
        )
        XCTAssertEqual(match?.url, "https://console.example.com/oauth/authorize?client_id=abc&state=xyz123")
        XCTAssertEqual(
            match?.spans,
            [
                TerminalCellSpan(row: 0, startColumn: 2, endColumn: 37),
                TerminalCellSpan(row: 1, startColumn: 2, endColumn: 35),
            ]
        )
    }

    func testHighlightRectsPaddingAndClamping() throws {
        let grid = try XCTUnwrap(
            TerminalViewportGridGeometry(
                columns: 40,
                rows: 10,
                origin: CGPoint(x: 4, y: 2),
                cellSize: CGSize(width: 8, height: 16)
            )
        )
        let bounds = CGRect(x: 0, y: 0, width: 328, height: 164)
        let spans = [
            TerminalCellSpan(row: 1, startColumn: 20, endColumn: 39),
            TerminalCellSpan(row: 2, startColumn: 0, endColumn: 10),
        ]
        let rects = grid.highlightRects(for: spans, in: bounds, horizontalPadding: 4, verticalPadding: 2)
        XCTAssertEqual(rects.count, 2)
        XCTAssertEqual(rects[0], CGRect(x: 160, y: 16, width: 168, height: 20))
        XCTAssertEqual(rects[1], CGRect(x: 0, y: 32, width: 96, height: 20))
    }

    func testLinkDetectorSecurityIRIProseRejectionAndRowWindowing() {
        // 1. IRI query/fragment and localhost? are accepted with clean non-ASCII percent encoding.
        let iriLines = [
            "Open https://example.com?q=日本語#节 ok",
            "Dev https://localhost?debug=1",
            "Puny https://xn--80ak6aa92e.com/login",
        ]
        let iri = TerminalLinkDetector.detectInViewportText(atColumn: 10, row: 0, columns: 60, viewportLines: iriLines)
        XCTAssertEqual(iri?.url, "https://example.com?q=日本語#节")
        XCTAssertNotNil(iri?.parsedWebURL)
        XCTAssertTrue(iri?.parsedWebURL?.absoluteString.contains("#") == true)

        let local = TerminalLinkDetector.detectInViewportText(atColumn: 8, row: 1, columns: 60, viewportLines: iriLines)
        XCTAssertEqual(local?.url, "https://localhost?debug=1")

        let puny = TerminalLinkDetector.detectInViewportText(atColumn: 10, row: 2, columns: 60, viewportLines: iriLines)
        XCTAssertEqual(puny?.url, "https://xn--80ak6aa92e.com/login")

        // 2. Non-ASCII IDN host is rejected; BiDi / zero-width chars break URL extraction cleanly.
        let spoofLines = [
            "https://аррӏе.com/login",
            "https://example.com/\u{202E}gpj.exe",
        ]
        XCTAssertNil(TerminalLinkDetector.detectInViewportText(atColumn: 10, row: 0, columns: 50, viewportLines: spoofLines))
        let bidi = TerminalLinkDetector.detectInViewportText(atColumn: 10, row: 1, columns: 50, viewportLines: spoofLines)
        XCTAssertEqual(bidi?.url, "https://example.com/")

        // 3. Hard-wrapped TUI URL does NOT swallow a capitalized prose sentence on the next line.
        let proseLines = [
            "  https://example.com/short/path/ab   ",
            "  Press Enter to continue             ",
        ]
        let noProse = TerminalLinkDetector.detectInViewportText(atColumn: 10, row: 0, columns: 40, viewportLines: proseLines)
        XCTAssertEqual(noProse?.url, "https://example.com/short/path/ab")

        // 4. Tall 80-row viewport only scans row ± 10 window and still finds link on row 65.
        var tall = Array(repeating: "plain log line", count: 80)
        tall[65] = "link https://example.com/row65 end"
        let found = TerminalLinkDetector.detectInViewportText(atColumn: 12, row: 65, columns: 60, viewportLines: tall)
        XCTAssertEqual(found?.url, "https://example.com/row65")
    }

    #if canImport(AppKit)
    @MainActor
    func testLiveGhosttySurfaceDetectsOSC8AndWrappedPlainURL() throws {
        final class HoverSpy: NSObject, TerminalSurfaceHoverLinkDelegate {
            var current: String?
            func terminalDidUpdateHoverLink(_ url: String?) {
                current = url
            }
        }

        let vpBox = OSAllocatedUnfairLock<InMemoryTerminalViewport?>(initialState: nil)
        let session = InMemoryTerminalSession(
            write: { _ in },
            resize: { vp in vpBox.withLock { $0 = vp } }
        )
        let controller = TerminalController(
            configuration: TerminalConfiguration(startingFrom: .default) { b in
                b.withCustom("link-previews", "true")
                b.withWindowPaddingX(4)
                b.withWindowPaddingY(2)
            }
        )
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
        view.controller = controller
        view.configuration = TerminalSurfaceOptions(backend: .inMemory(session), fontSize: 12)
        let spy = HoverSpy()
        view.delegate = spy

        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = view
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let wrappedURL = "https://example.com/very/long/path/that/wraps/across/multiple/lines/in/small/terminal?foo=bar&baz=123"
        let payload =
            "\u{1b}]8;id=l1;https://example.com/osc8\u{1b}\\Docs\u{1b}]8;;\u{1b}\\\r\n" +
            "go \(wrappedURL)\r\n"
        session.receive(payload)
        _ = session.waitForPendingOutput()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let vp = try XCTUnwrap(vpBox.withLock { $0 })
        let scale = window.backingScaleFactor
        let cellW = vp.cellWidthPixels > 0
            ? CGFloat(vp.cellWidthPixels) / scale
            : (view.bounds.width - 8) / CGFloat(vp.columns)
        let cellH = vp.cellHeightPixels > 0
            ? CGFloat(vp.cellHeightPixels) / scale
            : (view.bounds.height - 4) / CGFloat(vp.rows)
        let grid = try XCTUnwrap(
            TerminalViewportGridGeometry(
                columns: Int(vp.columns),
                rows: Int(vp.rows),
                origin: CGPoint(x: 4, y: 2),
                cellSize: CGSize(width: cellW, height: cellH)
            )
        )
        let lines = session.readViewportText()?.components(separatedBy: "\n") ?? []

        func probeCell(_ col: Int, _ row: Int) -> String? {
            let center = grid.center(forColumn: col, row: row)
            let loc = NSPoint(x: center.x, y: view.bounds.height - center.y)
            if let ev = NSEvent.mouseEvent(
                with: .mouseMoved,
                location: loc,
                modifierFlags: [.command],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 0,
                pressure: 0
            ) {
                view.mouseMoved(with: ev)
            }
            return spy.current
        }

        // Reset hover state first, then verify OSC 8 link on row 0.
        spy.current = nil
        let osc8 = TerminalLinkDetector.detect(
            atColumn: 1,
            row: 0,
            columns: grid.columns,
            rows: grid.rows,
            viewportLines: lines,
            probeGhosttyCell: probeCell
        )
        XCTAssertEqual(osc8?.url, "https://example.com/osc8")
        XCTAssertEqual(osc8?.spans, [TerminalCellSpan(row: 0, startColumn: 0, endColumn: 3)])

        // Verify 3-line wrapped plain URL when probing the 2nd wrapped row (row 2).
        spy.current = nil
        let wrapped = TerminalLinkDetector.detect(
            atColumn: 5,
            row: 2,
            columns: grid.columns,
            rows: grid.rows,
            viewportLines: lines,
            probeGhosttyCell: probeCell
        )
        XCTAssertEqual(wrapped?.url, wrappedURL)
        XCTAssertEqual(wrapped?.spans.count, 3)
        XCTAssertEqual(wrapped?.spans.first?.row, 1)
        XCTAssertEqual(wrapped?.spans.last?.row, 3)
    }
    #elseif canImport(UIKit)
    @MainActor
    func testIOSLongPressLinkContextMenuHighlightAndActions() throws {
        final class HoverSpy: NSObject, TerminalSurfaceHoverLinkDelegate {
            var current: String?
            func terminalDidUpdateHoverLink(_ url: String?) {
                current = url
            }
        }

        let session = InMemoryTerminalSession(write: { _ in }, resize: { _ in })
        let controller = TerminalController(
            configuration: TerminalConfiguration(startingFrom: .default) { b in
                b.withCustom("link-previews", "true")
                b.withWindowPaddingX(4)
                b.withWindowPaddingY(2)
            }
        )
        let view = NyaIOSTerminalView(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
        view.controller = controller
        view.configuration = TerminalSurfaceOptions(backend: .inMemory(session), fontSize: 12)
        let spy = HoverSpy()
        view.delegate = spy

        var openedLinks: [TerminalDetectedLink] = []
        view.onReadViewportLines = {
            session.readViewportText()?.components(separatedBy: "\n") ?? []
        }
        view.onProbeLinkAtPoint = { cell, grid, lines in
            guard let surface = view.surface else { return nil }
            let clearMods: TerminalInputModifiers = []
            let probeMods: TerminalInputModifiers = .super_
            spy.current = nil
            surface.sendMousePos(x: -1, y: -1, modifiers: clearMods)
            defer {
                surface.sendMousePos(x: -1, y: -1, modifiers: clearMods)
                spy.current = nil
            }
            return TerminalLinkDetector.detect(
                atColumn: cell.column,
                row: cell.row,
                columns: grid.columns,
                rows: grid.rows,
                viewportLines: lines,
                probeGhosttyCell: { col, row in
                    let center = grid.center(forColumn: col, row: row)
                    surface.sendMousePos(x: Double(center.x), y: Double(center.y), modifiers: probeMods)
                    return spy.current
                }
            )
        }
        view.onOpenDetectedLink = { link in
            openedLinks.append(link)
        }

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 240))
        let rootVC = UIViewController()
        rootVC.view.addSubview(view)
        window.rootViewController = rootVC
        window.makeKeyAndVisible()
        view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))

        let wrappedURL = "https://example.com/very/long/path/that/wraps/across/multiple/lines/in/small/terminal?foo=bar&baz=123"
        let payload =
            "plain text\r\n" +
            "\u{1b}]8;id=l1;https://example.com/osc8\u{1b}\\Docs\u{1b}]8;;\u{1b}\\\r\n" +
            "go \(wrappedURL)\r\n"
        session.receive(payload)
        _ = session.waitForPendingOutput()
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))

        let interaction = UIContextMenuInteraction(delegate: view)

        // Locate row 0 ("plain text"), row 1 ("Docs"), and row 3 (2nd line of wrapped URL).
        let cellH: CGFloat = 16
        let plainPoint = CGPoint(x: 20, y: 8)
        XCTAssertNil(view.contextMenuInteraction(interaction, configurationForMenuAtLocation: plainPoint))

        // Find exact point inside row 3 (wrapped URL's second row) via viewportCell(at:).
        var wrappedPoint: CGPoint?
        for y in stride(from: CGFloat(10), to: 140, by: 2) {
            if let cell = view.viewportCell(at: CGPoint(x: 40, y: y)), cell.row == 3 {
                wrappedPoint = CGPoint(x: 40, y: y)
                break
            }
        }
        let targetPoint = try XCTUnwrap(wrappedPoint, "expected viewport row 3 within bounds")
        let subviewCountBefore = view.subviews.count

        let config = try XCTUnwrap(
            view.contextMenuInteraction(interaction, configurationForMenuAtLocation: targetPoint)
        )

        // Competing edit-menu long press must be suppressed while link menu is active.
        let dummyLongPress = UILongPressGestureRecognizer()
        XCTAssertFalse(view.gestureRecognizerShouldBegin(dummyLongPress))

        // Highlight preview must be created, attached to window, and clear-backed for Safari lift.
        let highlight = try XCTUnwrap(
            view.contextMenuInteraction(
                interaction,
                configuration: config,
                highlightPreviewForItemWithIdentifier: config.identifier
            )
        )
        XCTAssertNotNil(highlight.view.window)
        XCTAssertEqual(highlight.parameters.backgroundColor, .clear)
        XCTAssertEqual(view.subviews.count, subviewCountBefore + 1)

        // Dismissal preview must target the same attached overlay.
        let dismissal = view.contextMenuInteraction(
            interaction,
            configuration: config,
            dismissalPreviewForItemWithIdentifier: config.identifier
        )
        XCTAssertNotNil(dismissal)

        // Ending the context menu must cleanly remove the highlight overlay and restore long-press.
        view.contextMenuInteraction(interaction, willEndFor: config, animator: nil)
        XCTAssertEqual(view.subviews.count, subviewCountBefore)
        XCTAssertTrue(view.gestureRecognizerShouldBegin(dummyLongPress))
        _ = cellH
        _ = openedLinks
    }
    #endif
}
