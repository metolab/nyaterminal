import Domain
import Foundation
import Navigation
import Testing

@Suite(.timeLimit(.minutes(1))) @MainActor struct RouteTests {
    @Test func routesRoundTripThroughLinks() throws {
        let machine = AppRoute.host(MachineID())
        let key = AppRoute.key(UUID())
        #expect(AppRoute(url: try #require(machine.url)) == machine)
        #expect(AppRoute(url: try #require(key.url)) == key)
    }

    @Test(arguments: [
        "https://host/\(UUID().uuidString)", "nyaterminal://host", "nyaterminal://host/not-a-uuid",
        "nyaterminal://pane/\(UUID().uuidString)", "nyaterminal://host/\(UUID().uuidString)/extra",
    ])
    func badLinksAreRefused(_ link: String) throws {
        #expect(AppRoute(url: try #require(URL(string: link))) == nil)
    }

    @Test func storeFollowsLinksAndForgetsRemovedSelection() throws {
        let store = SelectionStore()
        let machine = MachineID()
        let url = try #require(AppRoute.host(machine).url)
        #expect(store.open(url))
        #expect(store.selectedMachine == machine)
        #expect(store.selectedKey == nil)
        #expect(!store.open(try #require(URL(string: "other://x"))))
        #expect(store.selectedMachine == machine)
        store.clear(ifSelected: .key(UUID()))
        #expect(store.route != nil)
        store.clear(ifSelected: .host(machine))
        #expect(store.route == nil)
    }

    /// Files are a panel beside the machine now: asking for them keeps what is shown when it is on that machine.
    @Test func filesOpenThePanelBesideTheMachine() {
        let store = SelectionStore()
        let machine = MachineID()
        store.route = .workspace(machine, WorkspaceID("w1"))
        store.show(.files(machine, path: "/tmp"))
        #expect(store.route == .workspace(machine, WorkspaceID("w1")))
        #expect(store.filesPanel.isOpen)
        #expect(store.filesPanel.request?.path == "/tmp")
        let first = store.filesPanel.request
        store.show(.files(machine, path: "/tmp"))
        #expect(store.filesPanel.request != first, "asking again is a new ask")
        let other = MachineID()
        store.show(.files(other, path: nil))
        #expect(store.route == .machine(other))
        #expect(store.filesPanel.request?.machine == other)
        #expect(store.filesPanel.request?.isFollowed == false)
    }

    /// A path followed in a terminal: the browser went there itself, so the panel opens on it and keeps the window where it is.
    @Test func aFollowedPathOpensThePanelWithNoPlaceOfItsOwn() {
        let store = SelectionStore()
        let machine = MachineID()
        store.route = .workspace(machine, WorkspaceID("w1"))
        store.showFollowedFiles(on: machine)
        #expect(store.route == .workspace(machine, WorkspaceID("w1")))
        #expect(store.filesPanel.isOpen)
        #expect(store.filesPanel.request?.isFollowed == true)
        #expect(store.filesPanel.request?.path == nil)
    }

    /// Hosts and keys are in Settings, which has a selection of its own. The main window stays where it was.
    @Test func hostsAndKeysGoToSettings() {
        let store = SelectionStore()
        let machine = MachineID()
        let key = UUID()
        var sent: [AppRoute] = []
        store.onSettingsRoute = { sent.append($0) }
        store.route = .machine(machine)
        store.show(.host(machine))
        store.show(.key(key))
        #expect(sent == [.host(machine), .key(key)])
        #expect(store.route == .machine(machine))
        #expect(AppRoute.files(machine, path: nil).livesElsewhere && !AppRoute.machine(machine).livesElsewhere)
    }
}
