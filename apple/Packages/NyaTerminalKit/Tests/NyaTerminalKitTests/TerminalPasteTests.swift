import Foundation
import GhosttyTerminal
import os
import XCTest
@testable import NyaTerminalUI

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

@MainActor
final class TerminalPasteTests: XCTestCase {
    /// Verifies that pasting a file/image path through Ghostty's text path (`surfaceView.paste(text:)`)
    /// wraps the path in bracketed-paste markers (`ESC[200~ ... ESC[201~`) whenever the running program
    /// (such as Claude Code or Codex) enabled DECSET `?2004`, and leaves it unbracketed when `?2004` is off.
    func testGhosttySurfacePasteWrapsImagePathInBracketedPasteWhenMode2004Enabled() throws {
        let writtenBox = OSAllocatedUnfairLock<[Data]>(initialState: [])
        let memSession = InMemoryTerminalSession(
            write: { data in
                // Only record genuine user input (ignore automatic DA/OSC/focus replies if any).
                guard TerminalInputClassifier.isGenuineUserInput(data) else { return }
                writtenBox.withLock { $0.append(data) }
            },
            resize: { _ in },
            suppressesPixelOnlyResizes: true
        )

        let controller = SharedGhosttyController.shared.controller
        #if canImport(AppKit)
        let view = NyaMacTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        view.controller = controller
        view.configuration = TerminalSurfaceOptions(backend: .inMemory(memSession))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        #elseif canImport(UIKit)
        let view = NyaIOSTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        view.controller = controller
        view.configuration = TerminalSurfaceOptions(backend: .inMemory(memSession))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        let vc = UIViewController()
        vc.view.addSubview(view)
        window.rootViewController = vc
        window.makeKeyAndVisible()
        vc.view.layoutIfNeeded()
        #endif

        // Wait briefly for Ghostty's surface to materialize.
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            if view.paste(text: "") { break }
        }

        let imagePath = "/tmp/nyaterminal-drops/clipboard-20261220-150000-ab12.png"

        // 1. Enable DECSET ?2004 (Bracketed Paste Mode), just like Claude Code / Codex / zsh.
        memSession.receive(Data("\u{1B}[?2004h".utf8))
        memSession.waitForPendingOutput()
        writtenBox.withLock { $0.removeAll() }

        XCTAssertTrue(view.paste(text: imagePath), "Ghostty surface should accept paste(text:)")
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        let bracketedBytes = writtenBox.withLock { $0.reduce(Data(), +) }
        let bracketedString = String(decoding: bracketedBytes, as: UTF8.self)
        XCTAssertEqual(
            bracketedString,
            "\u{1B}[200~\(imagePath)\u{1B}[201~",
            "When DECSET ?2004 is enabled, pasted image path must be framed with ESC[200~ ... ESC[201~"
        )
        XCTAssertTrue(
            TerminalInputClassifier.isGenuineUserInput(bracketedBytes),
            "Bracketed paste payload must be classified as genuine user input"
        )

        // 2. Disable DECSET ?2004 — paste should send plain unbracketed path.
        memSession.receive(Data("\u{1B}[?2004l".utf8))
        memSession.waitForPendingOutput()
        writtenBox.withLock { $0.removeAll() }

        XCTAssertTrue(view.paste(text: imagePath))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))

        let plainBytes = writtenBox.withLock { $0.reduce(Data(), +) }
        let plainString = String(decoding: plainBytes, as: UTF8.self)
        XCTAssertEqual(
            plainString,
            imagePath,
            "When DECSET ?2004 is disabled, pasted image path should not have bracketed-paste markers"
        )

        #if canImport(AppKit)
        window.orderOut(nil)
        #endif
    }
}
