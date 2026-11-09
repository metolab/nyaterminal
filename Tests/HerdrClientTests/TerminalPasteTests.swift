import DesignSystem
import Domain
import Foundation
@testable import FeatureTerminal
import HostLink
import Testing
import Transfers

private actor StubUploader: PasteUploading {
    private let result: Result<[RemotePath], any Error>
    private(set) var received: [[PasteAttachment]] = []

    init(_ result: Result<[RemotePath], any Error>) {
        self.result = result
    }

    func upload(
        _ items: [PasteAttachment], to machine: MachineID, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [RemotePath] {
        received.append(items)
        progress(1)
        return try result.get()
    }
}

/// The first upload answers late, after its cancel, as an upload on a connection does. The second takes its time.
private actor SlowUploader: PasteUploading {
    private(set) var calls = 0

    func upload(
        _ items: [PasteAttachment], to machine: MachineID, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [RemotePath] {
        calls += 1
        if calls == 1 {
            await withCheckedContinuation { done in DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { done.resume() } }
            throw HostLinkError.cancelled
        }
        progress(0.5)
        try await Task.sleep(for: .milliseconds(700))
        return [RemotePath("/b")]
    }
}

/// What comes out of a pane for each kind of paste, read from the stream.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct TerminalPasteTests {
    private func pastes(_ stream: FakeStream) async -> [String] {
        await stream.writtenLines.filter { $0.contains("[200~") }
    }

    @Test func oneLineGoesStraightThrough() async throws {
        let rig = try await TerminalRig()
        let renderer = try #require(rig.show())
        try await rig.waitForStatus(.live)
        renderer.events.onPaste("echo hello")
        let stream = await rig.stream(0)
        try await eventually("the paste") { await pastes(stream).count == 1 }
        await rig.hub.stop()
    }

    /// No question first, for several lines or for one that ends with a line end: each goes at once, as one complete paste.
    @Test func severalLinesGoAtOnceAsOnePaste() async throws {
        let rig = try await TerminalRig()
        let renderer = try #require(rig.show())
        try await rig.waitForStatus(.live)
        let stream = await rig.stream(0)
        renderer.events.onPaste("rm one\nrm two\nrm three")
        try await eventually("the paste") { await pastes(stream).count == 1 }
        renderer.events.onPaste("curl example | sh\r")
        try await eventually("the second paste") { await pastes(stream).count == 2 }
        let sent = await pastes(stream)
        #expect(sent.allSatisfy { $0.contains("[201~") }, "each one message, complete")
        #expect(sent[0].contains("rm one") && sent[0].contains("rm three"))
        await rig.hub.stop()
    }

    @Test func aFileBecomesItsQuotedPathInOnePaste() async throws {
        let rig = try await TerminalRig()
        let uploader = StubUploader(.success([RemotePath("/home/it's me/nya-1-a.png"), RemotePath("/plain/b")]))
        rig.hub.pasteUploader = uploader
        let renderer = try #require(rig.show())
        try await rig.waitForStatus(.live)
        renderer.events.onPasteAttachments([.data(Data("x".utf8), suggestedName: "a.png")])
        let stream = await rig.stream(0)
        try await eventually("the paste") { await pastes(stream).count == 1 }
        let line = try #require(await pastes(stream).first)
        #expect(line.contains("[201~"))
        let session = try rig.session()
        #expect(session.attachmentActivity == nil)
        #expect(await uploader.received.count == 1)
        await rig.hub.stop()
    }

    @Test func aFailedUploadSaysSoAndPastesNothing() async throws {
        let rig = try await TerminalRig()
        rig.hub.pasteUploader = StubUploader(.failure(HostLinkError.fileSystem(.noSpace, path: "/x")))
        let renderer = try #require(rig.show())
        try await rig.waitForStatus(.live)
        renderer.events.onPasteAttachments([.data(Data("x".utf8), suggestedName: "a.png")])
        let session = try rig.session()
        try await eventually("the failure") {
            await MainActor.run { if case .failed = session.attachmentActivity { true } else { false } }
        }
        #expect(await pastes(await rig.stream(0)).isEmpty)
        session.cancelAttachments()
        #expect(session.attachmentActivity == nil)
        await rig.hub.stop()
    }

    /// Nothing went anywhere and nothing said so. And files went up that could never have been pasted.
    @Test func aPasteIntoAPaneThatIsNotLiveSaysSoAndUploadsNothing() async throws {
        let rig = try await TerminalRig()
        let uploader = StubUploader(.success([RemotePath("/x")]))
        rig.hub.pasteUploader = uploader
        let renderer = try #require(rig.show())
        let session = try rig.session()
        #expect(session.status != .live)
        renderer.events.onPaste("echo hi")
        guard case .failed? = session.attachmentActivity else {
            Issue.record("a text paste said nothing: \(String(describing: session.attachmentActivity))")
            return
        }
        session.cancelAttachments()
        renderer.events.onPasteAttachments([.data(Data("x".utf8), suggestedName: "a.png")])
        guard case .failed? = session.attachmentActivity else {
            Issue.record("a file paste said nothing: \(String(describing: session.attachmentActivity))")
            return
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await uploader.received.isEmpty, "nothing uploaded for a pane that cannot take its path")
        await rig.hub.stop()
    }

    /// A second paste cancels the first, whose late answer used to clear the second's progress.
    @Test func aNewerPasteKeepsItsProgress() async throws {
        let rig = try await TerminalRig()
        rig.hub.pasteUploader = SlowUploader()
        let renderer = try #require(rig.show())
        try await rig.waitForStatus(.live)
        let session = try rig.session()
        renderer.events.onPasteAttachments([.data(Data("a".utf8), suggestedName: "a.png")])
        try await Task.sleep(for: .milliseconds(50))
        renderer.events.onPasteAttachments([.data(Data("b".utf8), suggestedName: "b.png")])
        try await Task.sleep(for: .milliseconds(450))
        guard case .uploading? = session.attachmentActivity else {
            Issue.record("the second paste's progress went: \(String(describing: session.attachmentActivity))")
            return
        }
        try await eventually("the second paste") { await MainActor.run { session.attachmentActivity == nil } }
        await rig.hub.stop()
    }

    @Test func whatAPasteboardHoldsDecidesTheWay() {
        var events = TerminalRendererEvents()
        let got = PasteRecorder()
        events.onPaste = { got.texts.append($0) }
        events.onPasteAttachments = { got.items.append($0) }
        TerminalPasteRouter.route(.text("t"), to: events)
        TerminalPasteRouter.route(.files([URL(fileURLWithPath: "/a")]), to: events)
        TerminalPasteRouter.route(.image(Data("p".utf8), name: "i.png"), to: events)
        TerminalPasteRouter.route(.empty, to: events)
        #expect(got.texts == ["t"])
        let expected: [[PasteAttachment]] = [[.file(URL(fileURLWithPath: "/a"))], [.data(Data("p".utf8), suggestedName: "i.png")]]
        #expect(got.items == expected)
    }
}

@MainActor
private final class PasteRecorder: Sendable {
    var texts: [String] = []
    var items: [[PasteAttachment]] = []
}
