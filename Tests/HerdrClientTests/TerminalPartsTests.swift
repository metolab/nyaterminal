import CoreText
import Domain
@testable import FeatureTerminal
import Foundation
@testable import HerdrClient
import HostLink
import MachineRuntime
import TerminalBackend
import Testing

@Suite(.timeLimit(.minutes(1))) struct OutboxTests {
    private func drained(_ queue: inout OutboxQueue) -> [TerminalCommand] {
        var out: [TerminalCommand] = []
        while let command = queue.take() { out.append(command) }
        return out
    }

    @Test func keystrokesMergeAndKeepTheirOrder() {
        var queue = OutboxQueue(byteLimit: 1024)
        queue.add(.input(Data("a".utf8)))
        queue.add(.input(Data("b".utf8)))
        queue.add(.scroll(.older, lines: 1))
        queue.add(.input(Data("c".utf8)))
        #expect(drained(&queue) == [.input(Data("ab".utf8)), .scroll(.older, lines: 1), .input(Data("c".utf8))])
    }

    @Test func aPasteIsNeverMergedWithAnything() {
        var queue = OutboxQueue(byteLimit: 1024)
        queue.add(.input(Data("a".utf8)))
        queue.add(.paste(Data("p".utf8)))
        queue.add(.input(Data("\r".utf8)))
        #expect(drained(&queue) == [.input(Data("a".utf8)), .paste(Data("p".utf8)), .input(Data("\r".utf8))])
    }

    @Test func onlyTheLatestSizeIsKept() {
        var queue = OutboxQueue(byteLimit: 1024)
        queue.add(.resize(cols: 10, rows: 10))
        queue.add(.input(Data("x".utf8)))
        queue.add(.resize(cols: 20, rows: 20))
        #expect(drained(&queue) == [.input(Data("x".utf8)), .resize(cols: 20, rows: 20)])
    }

    @Test func scrollsInOneDirectionAddUp() {
        var queue = OutboxQueue(byteLimit: 1024)
        queue.add(.scroll(.older, lines: 1))
        queue.add(.scroll(.older, lines: 2))
        queue.add(.scroll(.newer, lines: 4))
        #expect(drained(&queue) == [.scroll(.older, lines: 3), .scroll(.newer, lines: 4)])
    }

    @Test func dragsCollapseToTheLatest() {
        var queue = OutboxQueue(byteLimit: 1024)
        queue.add(.mouse(.drag, button: .left, cell: TerminalCell(column: 1, row: 1)))
        queue.add(.mouse(.drag, button: .left, cell: TerminalCell(column: 2, row: 1)))
        queue.add(.mouse(.release, button: .left, cell: TerminalCell(column: 2, row: 1)))
        #expect(drained(&queue) == [
            .mouse(.drag, button: .left, cell: TerminalCell(column: 2, row: 1)),
            .mouse(.release, button: .left, cell: TerminalCell(column: 2, row: 1))
        ])
    }

    @Test func aStuckTransportCannotGrowItPastTheBound() {
        var queue = OutboxQueue(byteLimit: 100)
        for _ in 0..<1000 { queue.add(.input(Data(repeating: 65, count: 10))) }
        #expect(queue.pendingBytes <= 100)
        #expect(queue.droppedInputBytes == 9900)
        for row in 0..<10000 {
            queue.add(.mouse(.press, button: .left, cell: TerminalCell(column: 0, row: UInt16(clamping: row))))
        }
        #expect(queue.commands.count <= 4097)
    }

    @Test func drainingWritesInOrderAndEndsWhenFinished() async throws {
        let outbox = TerminalOutbox(byteLimit: 1024)
        outbox.add(.input(Data("a".utf8)))
        outbox.add(.resize(cols: 5, rows: 5))
        let seen = Recorder<TerminalCommand>()
        outbox.finish()
        try await outbox.drain { await seen.add($0) }
        #expect(await seen.items == [.input(Data("a".utf8)), .resize(cols: 5, rows: 5)])
    }

    @Test func drainingEndsOnCancellation() async {
        let outbox = TerminalOutbox(byteLimit: 1024)
        let task = Task { try await outbox.drain { _ in } }
        try? await Task.sleep(for: .milliseconds(20))
        task.cancel()
        // The wait is on an AsyncStream, which ends for a cancelled task.
        _ = await task.result
    }

    @Test func aRouterWithNowhereToGoIgnoresKeys() {
        let router = TerminalInputRouter()
        router.sendInput(.input(Data("x".utf8)))
        let outbox = TerminalOutbox(byteLimit: 1024)
        router.route(to: outbox)
        router.setAcceptsInput(false)
        router.sendInput(.input(Data("x".utf8)))
        router.sendControl(.resize(cols: 1, rows: 1))
        #expect(outbox.droppedInputBytes == 0)
    }
}

@Suite(.timeLimit(.minutes(1))) struct BackpressureGateTests {
    @Test func anOpenGatePasses() async throws {
        try await BackpressureGate().waitUntilOpen()
    }

    @Test func aShutGateHoldsUntilOpened() async throws {
        let gate = BackpressureGate()
        gate.setShut(true)
        let passed = Recorder<Int>()
        let task = Task {
            try await gate.waitUntilOpen()
            await passed.add(1)
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(await passed.items.isEmpty)
        gate.setShut(false)
        try await task.value
        #expect(await passed.items == [1])
    }

    @Test func aCancelledWaitEndsEvenIfNeverOpened() async {
        let gate = BackpressureGate()
        gate.setShut(true)
        let task = Task { try await gate.waitUntilOpen() }
        try? await Task.sleep(for: .milliseconds(20))
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
    }
}

@Suite(.timeLimit(.minutes(1))) struct ReattachPolicyTests {
    private let policy = ReattachPolicy(limits: {
        var limits = TerminalLimits()
        limits.backoff = BackoffPolicy(base: .seconds(1), maximum: .seconds(30), jitter: 0)
        limits.maxReattachAttempts = 3
        return limits
    }())

    @Test func takeoverIsNeverRetried() {
        for attempt in 1...5 {
            #expect(policy.decide(.closed(.takenOver), attempt: attempt, machineOnline: true) == .hold(.takenOver))
            #expect(policy.decide(.closed(.alreadyControlled), attempt: attempt, machineOnline: true) == .hold(.takenOver))
        }
    }

    @Test func whatIsGoneIsNotPolled() {
        #expect(policy.decide(.closed(.terminalNotFound), attempt: 1, machineOnline: true) == .hold(.paneClosed))
        #expect(policy.decide(.closed(.targetNotFound), attempt: 1, machineOnline: true) == .hold(.paneClosed))
        #expect(policy.decide(.closed(.terminalExited), attempt: 1, machineOnline: true) == .hold(.processExited))
        #expect(policy.decide(.closed(.serverShuttingDown), attempt: 1, machineOnline: true) == .waitForMachine(.serverStopped))
    }

    @Test func aLostConnectionRetriesWithBackoffThenAsks() {
        let end = TerminalEnd.link(.disconnected("gone"))
        #expect(policy.decide(end, attempt: 1, machineOnline: true) == .retry(after: .seconds(1), status: .reconnecting(attempt: 1)))
        #expect(policy.decide(end, attempt: 2, machineOnline: true) == .retry(after: .seconds(2), status: .reconnecting(attempt: 2)))
        guard case .hold(.failed) = policy.decide(end, attempt: 3, machineOnline: true) else {
            Issue.record("should have given up")
            return
        }
    }

    @Test func withTheMachineAwayItWaitsForTheMachineAndDoesNotCount() {
        let end = TerminalEnd.link(.disconnected("gone"))
        #expect(policy.decide(end, attempt: 99, machineOnline: false) == .waitForMachine(.offline))
        #expect(policy.decide(.machineNotConnected, attempt: 1, machineOnline: true) == .waitForMachine(.offline))
    }

    @Test func refusedChannelsSayItIsAboutSlots() {
        let end = TerminalEnd.link(.channelRefused("too many"))
        #expect(policy.decide(end, attempt: 1, machineOnline: true) == .retry(after: .seconds(1), status: .waitingForSlot))
    }

    @Test func aGapGetsAFullFrameAtOnce() {
        #expect(policy.decide(.gap, attempt: 1, machineOnline: true) == .retry(after: .zero, status: .reconnecting(attempt: 1)))
    }

    @Test func aHostKeyProblemIsLeftToTheMachinesAttention() {
        let key = HostKeyDescription(algorithm: "x", fingerprint: "y")
        #expect(policy.decide(.link(.hostKeyUnknown(key)), attempt: 1, machineOnline: true) == .waitForMachine(.offline))
    }

    @Test func errorsMapToEnds() {
        #expect(TerminalEnd.from(TerminalStreamFailure.protocolError("too long")) == .protocolError("too long"))
        #expect(TerminalEnd.from(TerminalStreamFailure.endOfStream(detail: "gone")) == .endOfStream(detail: "gone"))
        #expect(TerminalEnd.from(TerminalStreamFailure.link(.channelRefused("x"))) == .link(.channelRefused("x")))
        #expect(TerminalEnd.from(TerminalStreamFailure.cancelled) == .cancelled)
        #expect(TerminalEnd.from(HostLinkError.channelRefused("x")) == .link(.channelRefused("x")))
        #expect(TerminalEnd.from(HostLinkError.cancelled) == .cancelled)
    }

    @Test func herdrErrorsAreSaidAsStreamFailures() {
        #expect(HerdrError.responseTooLarge(limit: 5).terminalStreamFailure == .protocolError("a record went past 5 bytes"))
        #expect(HerdrError.link(.cancelled).terminalStreamFailure == .cancelled)
        #expect(HerdrError.cancelled.terminalStreamFailure == .cancelled)
        #expect(HerdrError.connectionClosed(detail: "eof").terminalStreamFailure == .endOfStream(detail: "eof"))
        #expect(HerdrError.server(code: "c", message: "m").terminalStreamFailure == .protocolError("c: m"))
    }
}

@Suite(.timeLimit(.minutes(1))) struct AttachPlannerTests {
    private let machine = MachineID()

    private func claim(
        _ name: String, selected: Bool = false, visible: Bool = false, grace: Bool = false, active: UInt64 = 0
    ) -> AttachClaim {
        AttachClaim(
            key: TerminalPaneKey(machine: machine, pane: PaneID(name)), isSelected: selected, isVisible: visible,
            isWithinGrace: grace, lastActive: active
        )
    }

    private func names(_ keys: Set<TerminalPaneKey>) -> Set<String> {
        Set(keys.map(\.pane.rawValue))
    }

    @Test func theLimitHoldsWhateverIsAsked() {
        let claims = (0..<30).map { claim("p\($0)", visible: true, active: UInt64($0)) }
        #expect(AttachPlanner.plan(claims, limit: 12).count == 12)
        #expect(AttachPlanner.plan(claims, limit: 0).isEmpty)
    }

    @Test func theSelectedOneAlwaysGoesFirst() {
        let claims = [claim("old", selected: true, visible: true, active: 1), claim("new", visible: true, active: 9)]
        #expect(names(AttachPlanner.plan(claims, limit: 1)) == ["old"])
    }

    @Test func onScreenBeatsJustLeftAndNewestBeatsOldest() {
        let claims = [
            claim("hidden", grace: true, active: 100),
            claim("older", visible: true, active: 1),
            claim("newer", visible: true, active: 2)
        ]
        #expect(names(AttachPlanner.plan(claims, limit: 2)) == ["older", "newer"])
        #expect(names(AttachPlanner.plan(claims, limit: 1)) == ["newer"])
        #expect(names(AttachPlanner.plan(claims, limit: 3)) == ["older", "newer", "hidden"])
    }

    @Test func pastItsGracePeriodAPaneClaimsNothing() {
        #expect(AttachPlanner.plan([claim("gone")], limit: 12).isEmpty)
    }
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct GridResizerTests {
    private func resizer(_ sent: Recorder<TerminalGrid>) -> GridResizer {
        GridResizer(debounce: .milliseconds(20)) { grid in Task { await sent.add(grid) } }
    }

    @Test func aBurstOfSizesIsOneResize() async throws {
        let sent = Recorder<TerminalGrid>()
        let resizer = resizer(sent)
        resizer.attached(with: TerminalGrid(columns: 80, rows: 24))
        for width in 81..<120 { resizer.viewReported(TerminalGrid(columns: UInt16(width), rows: 24)) }
        // By waiting for the send, not a fixed time: other suites share the main actor, and run real terminals on it.
        try await eventually("the resize") { await !sent.items.isEmpty }
        try await Task.sleep(for: .milliseconds(60))
        #expect(await sent.items == [TerminalGrid(columns: 119, rows: 24)])
    }

    @Test func theSameSizeIsNotSentAgain() async throws {
        let sent = Recorder<TerminalGrid>()
        let resizer = resizer(sent)
        let grid = TerminalGrid(columns: 80, rows: 24)
        resizer.viewReported(grid)
        resizer.attached(with: grid)
        resizer.viewReported(grid)
        try await Task.sleep(for: .milliseconds(60))
        #expect(await sent.items.isEmpty)
    }

    @Test func sizesNoTerminalShouldGetAreIgnored() async throws {
        let sent = Recorder<TerminalGrid>()
        let resizer = resizer(sent)
        resizer.attached(with: TerminalGrid(columns: 80, rows: 24))
        resizer.viewReported(TerminalGrid(columns: 0, rows: 0))
        resizer.viewReported(TerminalGrid(columns: 1, rows: 24))
        try await Task.sleep(for: .milliseconds(60))
        #expect(await sent.items.isEmpty)
        #expect(resizer.latest == nil)
    }

    @Test func withNoStreamNothingIsSentAndTheNextAttachCarriesIt() async throws {
        let sent = Recorder<TerminalGrid>()
        let resizer = resizer(sent)
        resizer.viewReported(TerminalGrid(columns: 90, rows: 30))
        try await Task.sleep(for: .milliseconds(60))
        #expect(await sent.items.isEmpty)
        #expect(resizer.latest == TerminalGrid(columns: 90, rows: 30))
    }

    @Test func aSizeThatChangedDuringAttachIsSentAtOnce() async throws {
        let sent = Recorder<TerminalGrid>()
        let resizer = resizer(sent)
        resizer.viewReported(TerminalGrid(columns: 100, rows: 30))
        resizer.attached(with: TerminalGrid(columns: 80, rows: 24))
        try await eventually("the resize") { await !sent.items.isEmpty }
        #expect(await sent.items == [TerminalGrid(columns: 100, rows: 30)])
    }
}

@Suite(.timeLimit(.minutes(1))) struct ScrollAndLinkTests {
    @Test func slowScrollingAddsUpToLines() {
        var scroll = ScrollAccumulator()
        #expect(scroll.lines(forPoints: 5, rowHeight: 20) == nil)
        #expect(scroll.lines(forPoints: 5, rowHeight: 20) == nil)
        let result = scroll.lines(forPoints: 12, rowHeight: 20)
        #expect(result?.0 == .older && result?.1 == 1)
    }

    @Test func aFlickIsManyLinesAndChangingDirectionForgetsTheRest() {
        var scroll = ScrollAccumulator()
        let up = scroll.lines(forPoints: 95, rowHeight: 20)
        #expect(up?.0 == .older && up?.1 == 4)
        let down = scroll.lines(forPoints: -40, rowHeight: 20)
        #expect(down?.0 == .newer && down?.1 == 2)
    }

    @Test func notchesAreWholeLines() {
        let result = ScrollAccumulator.lines(forNotches: -1)
        #expect(result?.0 == .newer && result?.1 == 3)
        #expect(ScrollAccumulator.lines(forNotches: 0) == nil)
    }

    @Test func onlySafeSchemesCanBeOpened() {
        #expect(TerminalLinks.openable("https://example.com/a?b=c") != nil)
        #expect(TerminalLinks.openable(" mailto:a@b.c ") != nil)
        #expect(TerminalLinks.openable("file:///etc/passwd") == nil)
        #expect(TerminalLinks.openable("x-evil://do-something") == nil)
        #expect(TerminalLinks.openable("javascript:alert(1)") == nil)
        #expect(TerminalLinks.openable("not a url") == nil)
    }

    @Test func aLinkIsFoundByColumnWithWideCharactersCountedAsTwo() {
        let row = "看这里 https://example.com/x 结束"
        // 3 wide characters and a space are 7 columns.
        #expect(TerminalLinks.link(inRow: row, atColumn: 8) == .web(URL(string: "https://example.com/x")!))
        #expect(TerminalLinks.link(inRow: row, atColumn: 1) == nil)
        #expect(TerminalLinks.link(inRow: row, atColumn: 60) == nil)
    }

    @Test func pathsAreLinksToFilesWithTheirLine() {
        func path(_ text: String) -> TerminalPathLink? {
            if case .path(let link) = TerminalLinks.classify(text) { return link }
            return nil
        }
        #expect(path("Sources/Foo.swift:42") == TerminalPathLink(path: "Sources/Foo.swift", line: 42))
        #expect(path("/home/me/a.swift:42:7") == TerminalPathLink(path: "/home/me/a.swift", line: 42))
        #expect(path("./a/b.ts:3-9") == TerminalPathLink(path: "./a/b.ts", line: 3))
        #expect(path("../x/y.md#L12-L20") == TerminalPathLink(path: "../x/y.md", line: 12))
        #expect(path("~/notes/todo.txt.") == TerminalPathLink(path: "~/notes/todo.txt"), "a sentence's full stop")
        #expect(path(".github/workflows/ci.yml") == TerminalPathLink(path: ".github/workflows/ci.yml"))
        #expect(path("/srv/My Files/a.txt") == TerminalPathLink(path: "/srv/My Files/a.txt"), "libghostty keeps spaces")
        for refused in ["$HOME/x", "~other/x", "notes.txt", "a.swift:12", "//net/share", "", "x-evil://a/b"] {
            #expect(TerminalLinks.classify(refused) == nil, "\(refused)")
        }
    }

    @Test func aFileLinkIsAPathOnThePanesMachineWhateverItsHost() {
        #expect(TerminalLinks.classify("file:///home/me/a%20b.swift") == .path(TerminalPathLink(path: "/home/me/a b.swift")))
        #expect(TerminalLinks.classify("file://build-box/srv/x.c#L9") == .path(TerminalPathLink(path: "/srv/x.c", line: 9)))
        #expect(TerminalLinks.classify("file:/etc/hosts") == .path(TerminalPathLink(path: "/etc/hosts")))
        #expect(TerminalLinks.classify("file://host") == nil)
        #expect(TerminalLinks.classify("file:relative/x") == nil)
        #expect(TerminalLinks.classify("https://example.com") == .web(URL(string: "https://example.com")!))
    }

    @Test func aFingerOnAPathFindsThePathNotASite() {
        let row = "⏺ Read(scripts/check.sh) and see github.com"
        // ⏺ is one column here, as the grid has it.
        #expect(TerminalLinks.link(inRow: row, atColumn: 9) == .path(TerminalPathLink(path: "scripts/check.sh")))
        #expect(TerminalLinks.link(inRow: row, atColumn: 2) == nil, "Read( is no link")
        if case .web(let url) = TerminalLinks.link(inRow: row, atColumn: 38) {
            #expect(url.host == "github.com")
        } else {
            Issue.record("an address with no scheme is still the system's to find")
        }
    }

    @Test func everyStateThatNeedsWordsHasThemAndOnlyTheRightOnesOfferAButton() {
        #expect(TerminalNotice(status: .live) == nil)
        #expect(TerminalNotice(status: .starting) == nil)
        #expect(TerminalNotice(status: .takenOver)?.action != nil)
        #expect(TerminalNotice(status: .waitingForSlot)?.action != nil)
        #expect(TerminalNotice(status: .failed("x"))?.action != nil)
        #expect(TerminalNotice(status: .failed("x"))?.detail == "x")
        for status: TerminalPaneStatus in [.offline, .serverStopped, .paneClosed, .processExited, .connecting] {
            #expect(TerminalNotice(status: status)?.action == nil, "\(status) comes back by itself or not at all")
        }
    }

    @MainActor @Test func preferencesSurviveAndStayInRange() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = TerminalPreferences(directory: directory)
        #expect(first.fontSize == nil)
        #expect(first.optionKey == .left)
        #expect(!first.copiesOnSelect, "a selection copies only once someone asks for it")
        first.fontSize = 500
        first.optionKey = .both
        first.copiesOnSelect = true
        let second = TerminalPreferences(directory: directory)
        #expect(second.fontSize == TerminalPreferences.fontSizeRange.upperBound)
        #expect(second.optionKey == .both)
        #expect(second.copiesOnSelect)
    }

    @MainActor @Test func fontsSurviveAndAnUnknownOneFallsBackAlone() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = TerminalPreferences(directory: directory)
        #expect(first.font == .jetBrainsMono)
        #expect(first.cjkFont == .pingFang)
        first.font = .hack
        first.cjkFont = .notoSansMonoCJK
        let second = TerminalPreferences(directory: directory)
        #expect(second.font == .hack)
        #expect(second.cjkFont == .notoSansMonoCJK)
        // A font a later version added, as that version would have written it: the rest of the file still reads.
        let file = directory.appendingPathComponent("terminal-preferences.json")
        let later = #"{"font":"someLaterFont","cjkFont":"notoSansMonoCJK","optionKey":"both","fontSize":15}"#
        try Data(later.utf8).write(to: file)
        let third = TerminalPreferences(directory: directory)
        #expect(third.font == .default)
        #expect(third.cjkFont == .notoSansMonoCJK)
        #expect(third.optionKey == .both)
        #expect(third.fontSize == 15)
    }

    @Test func everyFontShipsInTheBundle() {
        let families = Set(BundledFonts.files.flatMap { url in
            (CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor] ?? []).compactMap {
                CTFontDescriptorCopyAttribute($0, kCTFontFamilyNameAttribute) as? String
            }
        })
        for font in TerminalFont.allCases {
            #expect(families.contains(font.family), "\(font.family) is not in the bundle")
        }
        #expect(families.contains(TerminalCJKFont.notoSansMonoCJK.family))
    }
}

actor Recorder<Item: Sendable> {
    private(set) var items: [Item] = []
    func add(_ item: Item) { items.append(item) }
}

@Suite(.timeLimit(.minutes(1))) struct KeyboardReturnTests {
    @Test func aTapJustAfterComingBackLeavesTheKeyboardAndALaterOneDoesNot() {
        let now = ContinuousClock.now
        var state = KeyboardReturn()
        #expect(!state.holdsTap(at: now), "nothing came back yet")
        state.cameBack(hasKeyboard: true, at: now)
        #expect(state.holdsTap(at: now + .milliseconds(100)))
        #expect(state.holdsTap(at: now + KeyboardReturn.window - .milliseconds(1)))
        #expect(!state.holdsTap(at: now + KeyboardReturn.window))
    }

    @Test func aSurfaceThatHadNoKeyboardTakesATapAsUsual() {
        let now = ContinuousClock.now
        var state = KeyboardReturn()
        state.cameBack(hasKeyboard: false, at: now)
        #expect(!state.holdsTap(at: now + .milliseconds(100)))
    }
}

/// What a new pane's shell is told of its terminal's colors, read the way Claude Code reads it: the last field, 0 to 6 or 8 dark.
@Suite struct LaunchEnvironmentTests {
    private func readsAsDark(_ environment: [String: String]) throws -> Bool {
        let last = try #require(environment["COLORFGBG"]?.split(separator: ";").last.flatMap { Int($0) })
        return last <= 6 || last == 8
    }

    @Test func eachPaletteSaysWhatItIs() throws {
        #expect(try readsAsDark(TerminalLaunchEnvironment.forNewPane(dark: true)))
        #expect(try !readsAsDark(TerminalLaunchEnvironment.forNewPane(dark: false)))
        #expect(TerminalLaunchEnvironment.forNewPane(dark: false) == ["COLORFGBG": "0;15"])
    }
}

#if canImport(AppKit) && !canImport(UIKit)
import AppKit

/// Where a left press on a Mac goes. The view does what the route says; see "Selection over Claude Code on this Mac".
@Suite @MainActor struct TerminalLeftPressTests {
    private let cell = TerminalCell(column: 1, row: 1)

    private func press(_ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1
        ))
    }

    private func events(takes: Bool) -> TerminalRendererEvents {
        var events = TerminalRendererEvents()
        events.programTakesPlainDrags = { takes }
        return events
    }

    @Test func aPlainPressIsTheProgramsWhereItTakesThem() throws {
        var route = TerminalLeftPress()
        #expect(route.begin(try press(), cell: cell, hasSelection: false, events: events(takes: true)) == .program)
        #expect(!route.isLibghostty, "its drag and release skip libghostty too")
        #expect(route.begin(try press(), cell: cell, hasSelection: true, events: events(takes: true)) == .programAfterClearing)
        #expect(route.begin(try press(), cell: cell, hasSelection: false, events: events(takes: false)) == .libghostty)
        #expect(route.isLibghostty)
    }

    /// Shift selects and Command opens links, as anywhere; Option is the program's, as in Ghostty. Off the grid is libghostty's.
    @Test func modifiersAndNoCellKeepThePressLocal() throws {
        var route = TerminalLeftPress()
        let takes = events(takes: true)
        #expect(route.begin(try press(.shift), cell: cell, hasSelection: false, events: takes) == .libghostty)
        #expect(route.begin(try press(.command), cell: cell, hasSelection: false, events: takes) == .libghostty)
        #expect(route.begin(try press([.shift, .option]), cell: cell, hasSelection: false, events: takes) == .libghostty)
        #expect(route.begin(try press(.option), cell: cell, hasSelection: false, events: takes) == .program)
        #expect(route.begin(try press(), cell: nil, hasSelection: false, events: takes) == .libghostty)
    }
}
#endif
