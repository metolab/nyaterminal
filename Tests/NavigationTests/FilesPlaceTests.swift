import Domain
import Foundation
import Navigation
import Testing

/// The Files panel is each tab's own, and a machine's page has its own.
@Suite(.timeLimit(.minutes(1))) @MainActor struct FilesPlaceTests {
    @Test func eachTabKeepsItsOwnPanel() {
        let store = SelectionStore()
        let machine = MachineID()
        store.route = .workspace(machine, WorkspaceID("w1"))
        var shown = FilesPlace.tab(machine, TabID("t1"))
        store.placeOfFiles = { shown }
        store.isFilesOpen = true
        #expect(store.isFilesOpen)
        shown = .tab(machine, TabID("t2"))
        #expect(!store.isFilesOpen, "another tab has its own, closed")
        store.isFilesOpen.toggle()
        shown = .tab(machine, TabID("t1"))
        #expect(store.isFilesOpen, "the first tab as it left it")
        store.isFilesOpen = false
        shown = .tab(machine, TabID("t2"))
        #expect(store.isFilesOpen, "closing one leaves the other open")
    }

    /// With no tab, as on a machine's page, the machine's own. A link to files on another machine opens it there.
    @Test func aMachinesPageHasItsOwnAndALinkOpensItWhereItGoes() {
        let store = SelectionStore()
        let (machine, other) = (MachineID(), MachineID())
        store.route = .machine(machine)
        #expect(store.filesPlace == .machine(machine))
        store.show(.files(other, path: "/tmp"))
        #expect(store.route == .machine(other))
        #expect(store.filesPlace == .machine(other))
        #expect(store.isFilesOpen)
        #expect(store.filesPanel.request?.place == .machine(other), "the ask is for the browser where it was made")
        store.route = .machine(machine)
        #expect(!store.isFilesOpen, "the first machine's page has its own, closed")
    }

    /// A path followed in a terminal is for the browser of the tab it was followed in.
    @Test func aFollowedPathIsForTheTabItWasIn() {
        let store = SelectionStore()
        let machine = MachineID()
        store.route = .workspace(machine, WorkspaceID("w1"))
        store.placeOfFiles = { .tab(machine, TabID("t2")) }
        store.showFollowedFiles(on: machine)
        #expect(store.filesPanel.request?.place == .tab(machine, TabID("t2")))
        #expect(store.isFilesOpen)
    }
}
