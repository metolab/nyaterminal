import Foundation
import Testing
import TerminalBackend
@testable import FeatureTerminal

/// The input box's text, as what a pane is sent. See "The input box" in docs/ARCHITECTURE.md.
@Suite struct TerminalComposeRuleTests {
    private func text(_ command: TerminalCommand) -> String? {
        switch command {
        case .input(let data), .paste(let data): String(bytes: data, encoding: .utf8)
        default: nil
        }
    }

    @Test func aShortLineGoesAsKeysWithoutTheBlankAroundIt() throws {
        let commands = try TerminalCompose.commands(for: "\n  /compact  \n\n")
        #expect(commands == [.input(Data("/compact".utf8))])
    }

    @Test func severalLinesAreOnePasteWithLineEndsAsReturn() throws {
        let commands = try TerminalCompose.commands(for: "first line\nsecond line\r\nthird")
        #expect(commands.count == 1)
        guard case .paste = commands.first else {
            Issue.record("expected one paste, got \(commands)")
            return
        }
        #expect(text(commands[0]) == "\u{1b}[200~first line\rsecond line\rthird\u{1b}[201~")
    }

    @Test func aTabOrALongLineIsAPasteToo() throws {
        guard case .paste? = try TerminalCompose.commands(for: "a\tb").first else {
            Issue.record("a tab would complete in a shell if typed")
            return
        }
        let long = String(repeating: "长", count: TerminalCompose.typedLimit + 1)
        guard case .paste? = try TerminalCompose.commands(for: long).first else {
            Issue.record("past the limit it is a paste")
            return
        }
        let atLimit = String(repeating: "长", count: TerminalCompose.typedLimit)
        #expect(try TerminalCompose.commands(for: atLimit) == [.input(Data(atLimit.utf8))])
    }

    @Test func controlCharactersNeverArriveAsKeys() throws {
        let commands = try TerminalCompose.commands(for: "a\u{1b}[31mb\u{7f}c\u{0f}")
        #expect(commands == [.input(Data("a[31mbc".utf8))])
    }

    @Test func nothingToSendIsNothing() throws {
        #expect(try TerminalCompose.commands(for: " \n\t \n").isEmpty)
        #expect(try TerminalCompose.commands(for: "\u{1b}\u{1b}").isEmpty)
        #expect(!TerminalCompose.hasText("  \n"))
        #expect(TerminalCompose.hasText(" 你好 "))
    }

    @Test func tooLongForOneMessageIsRefused() {
        let huge = String(repeating: "x\n", count: TerminalCommand.maxInputBytes / 2 + 1)
        #expect(throws: TerminalPaste.Failure.self) { try TerminalCompose.commands(for: huge) }
    }

    @Test func theRowsKeysAreTheTerminalsOwn() {
        #expect(TerminalComposeKey.escape.bytes == Data([0x1B]))
        #expect(TerminalComposeKey.backTab.bytes == Data("\u{1b}[Z".utf8))
        #expect(TerminalComposeKey.interrupt.bytes == Data([0x03]))
        #expect(TerminalComposeKey.up.bytes == Data("\u{1b}[A".utf8))
        #expect(TerminalComposeKey.left.bytes == Data("\u{1b}[D".utf8))
        #expect(TerminalComposeKey.enter.bytes == Data([0x0D]))
    }

    /// Left with a draft in it, the box is one line: the first with anything on it, and how many more.
    @Test func aDraftAtRestIsItsFirstLineAndACount() {
        #expect(TerminalCompose.collapsed("把这个函数改成异步的，\n顺便补上错误处理，\n然后跑一下测试") == ("把这个函数改成异步的，", 2))
        #expect(TerminalCompose.collapsed("\n\n  fix the test  \n\n") == ("fix the test", 0))
        #expect(TerminalCompose.collapsed("one long line that wraps on a phone") == ("one long line that wraps on a phone", 0))
        #expect(TerminalCompose.collapsed(" \n ") == ("", 0))
    }
}

/// The input box against a pane's stream: what goes out, in which messages, and what the draft does.
@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct TerminalComposeSessionTests {
    /// The text of each `terminal.input` written so far, in order.
    private func inputs(_ stream: FakeStream) async -> [String] {
        await stream.writtenLines.compactMap { line -> String? in
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  object["type"] as? String == "terminal.input" else { return nil }
            return object["text"] as? String
        }
    }

    private func liveRig() async throws -> (TerminalRig, FakeRenderer, FakeStream) {
        let rig = try await TerminalRig { $0.composeReturnDelay = .milliseconds(30) }
        let renderer = try #require(rig.show())
        try await rig.waitForStatus(.live)
        return (rig, renderer, await rig.stream(0))
    }

    @Test func aLineGoesAsKeysThenReturnAsItsOwnMessage() async throws {
        let (rig, _, stream) = try await liveRig()
        let session = rig.session()
        session.draft = "echo nya \n"
        #expect(session.sendDraft(pressingReturn: true))
        #expect(session.draft.isEmpty)
        try await eventually("the text and its Return") { await inputs(stream).suffix(2) == ["echo nya", "\r"] }
        await rig.hub.stop()
    }

    @Test func severalLinesArePastedThenReturned() async throws {
        let (rig, _, stream) = try await liveRig()
        let session = rig.session()
        session.draft = "第一行\n第二行"
        #expect(session.sendDraft(pressingReturn: true))
        try await eventually("the paste and its Return") {
            await inputs(stream).suffix(2) == ["\u{1b}[200~第一行\r第二行\u{1b}[201~", "\r"]
        }
        await rig.hub.stop()
    }

    @Test func insertingSendsNoReturn() async throws {
        let (rig, _, stream) = try await liveRig()
        let session = rig.session()
        session.draft = "git status"
        #expect(session.sendDraft(pressingReturn: false))
        session.send(.escape)
        // Keys queued together go out as one message, so the Escape may share the text's.
        try await eventually("the text and the key after it") { await inputs(stream).contains { $0.hasSuffix("\u{1b}") } }
        try await Task.sleep(for: .milliseconds(80))
        let sent = await inputs(stream)
        #expect(sent.contains { $0.hasPrefix("git status") })
        #expect(!sent.contains { $0.contains("\r") })
        await rig.hub.stop()
    }

    @Test func aPaneThatIsNotLiveKeepsTheDraftAndSaysWhy() async throws {
        let (rig, _, stream) = try await liveRig()
        let session = rig.session()
        rig.hub.contextChanged(TerminalPaneContext(machine: rig.machine, pane: rig.panes[0], isSelected: true, isLive: false))
        session.draft = "kept"
        #expect(!session.sendDraft(pressingReturn: true))
        #expect(session.draft == "kept")
        guard case .failed? = session.attachmentActivity else {
            Issue.record("a refused send says so, as a refused paste does")
            return
        }
        try await Task.sleep(for: .milliseconds(80))
        #expect(await !inputs(stream).contains { $0.contains("kept") || $0 == "\r" })
        await rig.hub.stop()
    }

    @Test func anEmptyDraftSendsNothing() async throws {
        let (rig, _, stream) = try await liveRig()
        let session = rig.session()
        session.draft = "  \n "
        #expect(!session.draftCanBeSent)
        #expect(!session.sendDraft(pressingReturn: true))
        try await Task.sleep(for: .milliseconds(80))
        #expect(await !inputs(stream).contains("\r"))
        await rig.hub.stop()
    }

    @Test func theSurfaceSaysWhenItHasTheKeyboardAndAsksForTheBox() async throws {
        let (rig, renderer, _) = try await liveRig()
        let session = rig.session()
        #expect(!session.surfaceHasKeyboard)
        renderer.events.onFocus()
        #expect(session.surfaceHasKeyboard)
        renderer.events.onBlur()
        #expect(!session.surfaceHasKeyboard)
        let before = session.composeRequests
        renderer.events.onCompose()
        #expect(session.composeRequests == before + 1)
        await rig.hub.stop()
    }

    @Test func eachPaneKeepsItsOwnDraft() async throws {
        let rig = try await TerminalRig(panes: 2)
        rig.session(0).draft = "for the first"
        rig.session(1).draft = "for the second"
        #expect(rig.session(0).draft == "for the first")
        #expect(rig.session(1).draft == "for the second")
        await rig.hub.stop()
    }
}
