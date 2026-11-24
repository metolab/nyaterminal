import Domain
import Fleet
import Foundation
import MachineRuntime
import Navigation
import Testing
@testable import FeatureNotifications

@MainActor
@Suite(.timeLimit(.minutes(1))) struct AgentNotifierTests {
    private let lab = Lab()
    private let poster = RecordingPoster()
    private let defaults: UserDefaults
    /// The tab a person is looking at, if any.
    private let shown = Shown()
    private let notifier: AgentNotifier

    final class Shown {
        var tab: (MachineID, TabID)?
    }

    init() throws {
        let suite = "AgentNotifierTests.\(UUID().uuidString)"
        defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let shown = shown
        notifier = AgentNotifier(dependencies: AgentNotifierDependencies(
            updates: { AsyncStream { $0.finish() } }, poster: poster,
            isShown: { machine, tab in shown.tab.map { $0.0 == machine && $0.1 == tab } ?? false },
            settle: .milliseconds(60), defaults: defaults
        ))
    }

    /// Long enough for a finish to settle and be sent.
    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(250))
        await notifier.delivered()
    }

    @Test func aFinishIsToldOnceItHoldsAndTheSystemIsAskedFirst() async throws {
        notifier.receive(lab.snapshot([lab.pane("p1", .working, terminal: "term-1")]))
        notifier.receive(lab.snapshot([lab.pane("p1", .done, terminal: "term-1")]))
        #expect(poster.posted.isEmpty)
        try await settle()
        let notice = try #require(poster.posted.first)
        #expect(poster.posted.count == 1)
        #expect(poster.asked == 1)
        #expect(notifier.permission == .allowed)
        #expect(notice.kind == .finished)
        #expect(notice.title.contains("claude"))
        #expect(notice.subtitle == "lab · api")
        #expect(notice.body == "Fix the login bug")
        #expect(notice.link == AppRoute.pane(lab.machine, PaneID("p1")).url)
    }

    @Test func aFinishThatGoesBackToWorkIsNotTold() async throws {
        notifier.receive(lab.snapshot([lab.pane("p1", .working)]))
        notifier.receive(lab.snapshot([lab.pane("p1", .done)]))
        notifier.receive(lab.snapshot([lab.pane("p1", .working)]))
        try await settle()
        #expect(poster.posted.isEmpty)
        #expect(poster.withdrawn.isEmpty)
    }

    @Test func aQuestionIsToldAtOnceAndTakenBackOnceAnswered() async throws {
        notifier.receive(lab.snapshot([lab.pane("p1", .working)]))
        notifier.receive(lab.snapshot([lab.pane("p1", .blocked)]))
        await notifier.delivered()
        let notice = try #require(poster.posted.first)
        #expect(notice.kind == .blocked)
        notifier.receive(lab.snapshot([lab.pane("p1", .working)]))
        await notifier.delivered()
        #expect(poster.withdrawn == [notice.id])
    }

    @Test func theTabInFrontOfAPersonRaisesNothingAndAnotherTabDoes() async throws {
        var lab = lab
        lab.tabs.append(WorkspaceTab(id: TabID("t2"), workspaceID: WorkspaceID("w1"), number: 2, label: ""))
        shown.tab = (lab.machine, TabID("t1"))
        notifier.receive(lab.snapshot([lab.pane("p1", .working), lab.pane("p2", .working, tab: "t2")]))
        notifier.receive(lab.snapshot([lab.pane("p1", .blocked), lab.pane("p2", .blocked, tab: "t2")]))
        await notifier.delivered()
        #expect(poster.posted.map(\.subtitle) == ["lab · api › 2"])
    }

    @Test func whatIsTurnedOffInSettingsRaisesNothing() async throws {
        defaults.set(false, forKey: NotificationSettingKeys.finished)
        notifier.receive(lab.snapshot([lab.pane("p1", .working), lab.pane("p2", .working)]))
        notifier.receive(lab.snapshot([lab.pane("p1", .done), lab.pane("p2", .blocked)]))
        try await settle()
        #expect(poster.posted.map(\.kind) == [.blocked])
    }

    @Test func aPersonWhoSaidNoIsNotAskedAgain() async throws {
        poster.answer = .denied
        notifier.receive(lab.snapshot([lab.pane("p1", .working)]))
        notifier.receive(lab.snapshot([lab.pane("p1", .blocked)]))
        await notifier.delivered()
        #expect(poster.asked == 0)
    }

    @Test func anOpenedNoticeGoesWhereItsAgentIsNow() async throws {
        var opened: [AppRoute] = []
        notifier.onOpen = { opened.append($0) }
        notifier.receive(lab.snapshot([lab.pane("p1", .working, terminal: "term-1")]))
        notifier.receive(lab.snapshot([lab.pane("p1", .blocked, terminal: "term-1")]))
        await notifier.delivered()
        let notice = try #require(poster.posted.first)
        notifier.receive(lab.snapshot([lab.pane("p7", .blocked, terminal: "term-1")]))
        poster.onOpen?(notice.id, notice.link)
        #expect(opened == [.pane(lab.machine, PaneID("p7"))])
        // An agent the app no longer knows: the pane the notice was about.
        notifier.receive(lab.snapshot([]))
        poster.onOpen?(notice.id, notice.link)
        #expect(opened.last == .pane(lab.machine, PaneID("p1")))
    }

    @Test func aNoticeIsOnePerAgent() async throws {
        notifier.receive(lab.snapshot([lab.pane("p1", .working, terminal: "term-1")]))
        notifier.receive(lab.snapshot([lab.pane("p1", .blocked, terminal: "term-1")]))
        notifier.receive(lab.snapshot([lab.pane("p1", .done, terminal: "term-1")]))
        try await settle()
        #expect(poster.posted.map(\.kind) == [.blocked, .finished])
        #expect(Set(poster.posted.map(\.id)).count == 1)
    }
}
