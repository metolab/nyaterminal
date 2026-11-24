import Domain
import Fleet
import Foundation
import MachineRuntime
import Testing
@testable import FeatureNotifications

@Suite(.timeLimit(.minutes(1))) struct AgentChangesTests {
    private let lab = Lab()

    private func key(_ pane: Pane) -> AgentKey { AgentKey(machine: lab.machine, pane: pane) }

    @Test func theFirstLookSaysNothing() {
        var changes = AgentChanges()
        #expect(changes.follow(lab.snapshot([lab.pane("p1", .done), lab.pane("p2", .blocked)])).isEmpty)
    }

    @Test func workingToDoneIsAFinishAndAnythingToBlockedAQuestion() {
        var changes = AgentChanges()
        let (one, two) = (lab.pane("p1", .working), lab.pane("p2", .idle))
        _ = changes.follow(lab.snapshot([one, two]))
        let next = changes.follow(lab.snapshot([lab.pane("p1", .done), lab.pane("p2", .blocked)]))
        #expect(next == [.finished(key(one)), .blocked(key(two))])
    }

    @Test func blockedToDoneIsAFinishAndDoneToBlockedAQuestion() {
        var changes = AgentChanges()
        _ = changes.follow(lab.snapshot([lab.pane("p1", .blocked)]))
        #expect(changes.follow(lab.snapshot([lab.pane("p1", .done)])) == [.finished(key(lab.pane("p1", .done)))])
        #expect(changes.follow(lab.snapshot([lab.pane("p1", .blocked)])) == [.blocked(key(lab.pane("p1", .done)))])
    }

    @Test func lookingAtItOrGoingBackToWorkIsOver() {
        var changes = AgentChanges()
        let pane = lab.pane("p1", .working)
        _ = changes.follow(lab.snapshot([pane]))
        _ = changes.follow(lab.snapshot([lab.pane("p1", .done)]))
        #expect(changes.follow(lab.snapshot([lab.pane("p1", .idle)])) == [.over(key(pane))])
        _ = changes.follow(lab.snapshot([lab.pane("p1", .blocked)]))
        #expect(changes.follow(lab.snapshot([lab.pane("p1", .working)])) == [.over(key(pane))])
    }

    @Test func workingToIdleAndIdleToWorkingAreNothing() {
        var changes = AgentChanges()
        _ = changes.follow(lab.snapshot([lab.pane("p1", .working)]))
        #expect(changes.follow(lab.snapshot([lab.pane("p1", .idle)])).isEmpty)
        #expect(changes.follow(lab.snapshot([lab.pane("p1", .working)])).isEmpty)
    }

    @Test func aClosedPaneThatWasDoneIsOver() {
        var changes = AgentChanges()
        let pane = lab.pane("p1", .done)
        _ = changes.follow(lab.snapshot([pane, lab.pane("p2", .working)]))
        #expect(changes.follow(lab.snapshot([lab.pane("p2", .working)])) == [.over(key(pane))])
    }

    @Test func unknownOverwritesNothing() {
        var changes = AgentChanges()
        _ = changes.follow(lab.snapshot([lab.pane("p1", .working)]))
        #expect(changes.follow(lab.snapshot([lab.pane("p1", .unknown)])).isEmpty)
        #expect(changes.follow(lab.snapshot([lab.pane("p1", .done)])).count == 1)
    }

    @Test func aStaleOrOfflineMachineCountsForNothingAndWhatFinishedMeanwhileIsToldOnce() {
        var changes = AgentChanges()
        var lab = lab
        let pane = lab.pane("p1", .working)
        _ = changes.follow(lab.snapshot([pane]))
        lab.connection = .syncing
        #expect(changes.follow(lab.snapshot([lab.pane("p1", .done)])).isEmpty)
        lab.connection = .online
        lab.refreshIsFailing = true
        #expect(changes.follow(lab.snapshot([lab.pane("p1", .done)])).isEmpty)
        lab.refreshIsFailing = false
        #expect(changes.follow(lab.snapshot([lab.pane("p1", .done)])) == [.finished(key(pane))])
        #expect(changes.follow(lab.snapshot([lab.pane("p1", .done)])).isEmpty)
    }

    @Test func anAgentIsItsTerminalWhereverItsPaneMoves() {
        var changes = AgentChanges()
        let before = lab.pane("p1", .working, terminal: "term-1")
        _ = changes.follow(lab.snapshot([before]))
        let after = lab.pane("p9", .done, terminal: "term-1", tab: "t2")
        #expect(changes.follow(lab.snapshot([after])) == [.finished(key(before))])
        #expect(key(before) == key(after))
    }

    @Test func aMachineTakenOutOfTheListLeavesNothingOut() {
        var changes = AgentChanges()
        let pane = lab.pane("p1", .working)
        _ = changes.follow(lab.snapshot([pane]))
        _ = changes.follow(lab.snapshot([lab.pane("p1", .done)]))
        #expect(changes.follow(FleetSnapshot()) == [.over(key(pane))])
    }
}
