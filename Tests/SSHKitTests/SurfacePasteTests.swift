import AppKit
import DesignSystem
@testable import FeatureTerminal
import Foundation
import os
import Testing
import Transfers

/// libghostty's own ways in, on a real surface: its text path and a drop. Each has to end at the app's paste, never as keys.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct SurfacePasteTests {
    private final class Recorder: Sendable {
        let input = DataLog()
        @MainActor var pastes: [String] = []
        @MainActor var attachments: [[PasteAttachment]] = []
    }

    private func surface() async throws -> (GhosttyRenderer, TerminalSurfaceView, NSWindow, Recorder) {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let recorder = Recorder()
        var events = TerminalRendererEvents()
        events.onInput = { data in recorder.input.append(data) }
        events.onPaste = { recorder.pastes.append($0) }
        events.onPasteAttachments = { recorder.attachments.append($0) }
        let factory = GhosttyRendererFactory(preferences: TerminalPreferences(directory: nil))
        let renderer = try #require(factory.makeRenderer(events: events) as? GhosttyRenderer)
        let window = NSWindow(
            contentRect: CGRect(x: -30_000, y: 40, width: 600, height: 400), styleMask: [.borderless], backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none  // see LabPane: off screen, it would hold a global queue thread for good
        window.contentView = renderer.platformView
        window.orderFrontRegardless()
        let view = try #require(renderer.platformView as? TerminalSurfaceView)
        #expect(await eventually { await MainActor.run { view.fontSize != nil } }, "a surface")
        return (renderer, view, window, recorder)
    }

    @Test func libghosttysTextPathEndsAtThePaste() async throws {
        let (renderer, view, window, recorder) = try await surface()
        defer { window.close() }
        // A server cannot turn the fence off: whatever it sends, the mode is said again after it.
        renderer.feed.receive(Data("\u{1b}[?2004l\u{1b}c".utf8))
        renderer.waitUntilParsed()
        #expect(view.paste(text: "rm one\nrm two\u{1b}[201~\r"))
        #expect(await eventually { await MainActor.run { recorder.pastes.count == 1 } }, "the paste")
        #expect(recorder.pastes.first?.contains("rm one\nrm two") == true)
        #expect(recorder.input.all.isEmpty, "nothing went out as keys: \(recorder.input.all)")
        #expect(renderer.typeText("x"))
        #expect(await eventually { recorder.input.all == [Data("x".utf8)] }, "a key")
    }

    @Test func aDropOfTextIsAPaste() async throws {
        let (_, view, window, recorder) = try await surface()
        defer { window.close() }
        let board = NSPasteboard(name: NSPasteboard.Name("nya-drop-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("echo one\necho two", forType: .string)
        let drag = FakeDrag(board: board)
        #expect(view.draggingEntered(drag) == .copy)
        #expect(view.performDragOperation(drag))
        #expect(recorder.pastes == ["echo one\necho two"])
        try await Task.sleep(for: .milliseconds(100))
        #expect(recorder.input.all.isEmpty, "nothing went out as keys")
    }

    @Test func aDropOfAFileIsUploadedNotTyped() async throws {
        let (_, view, window, recorder) = try await surface()
        defer { window.close() }
        let board = NSPasteboard(name: NSPasteboard.Name("nya-drop-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        let file = URL(fileURLWithPath: "/etc/hosts")
        board.writeObjects([file as NSURL])
        #expect(view.performDragOperation(FakeDrag(board: board)))
        #expect(recorder.attachments == [[.file(file)]])
        #expect(recorder.pastes.isEmpty)
        try await Task.sleep(for: .milliseconds(100))
        #expect(recorder.input.all.isEmpty, "no local path was typed")
    }
}

final class DataLog: Sendable {
    private let lock = OSAllocatedUnfairLock<[Data]>(initialState: [])
    func append(_ data: Data) { lock.withLock { $0.append(data) } }
    var all: [Data] { lock.withLock { $0 } }
}

/// Only what a drop reads.
private final class FakeDrag: NSObject, NSDraggingInfo {
    let board: NSPasteboard
    init(board: NSPasteboard) { self.board = board }
    var draggingPasteboard: NSPasteboard { board }
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(
        options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
        using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
    func resetSpringLoading() {}
}
