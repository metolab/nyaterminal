import Domain
import Foundation
import Observation

/// A place a machine's files were asked to start at: a link, or a pane's Files Here. Each ask is new, even to the same place.
public struct FilesRequest: Hashable, Sendable {
    public let machine: MachineID
    public let path: String?
    public let id = UUID()

    public init(machine: MachineID, path: String?) {
        self.machine = machine
        self.path = path
    }
}

/// The Files panel beside whatever the window shows. It shows the selected machine's files, so it has no machine of its own.
public struct FilesPanelState: Hashable, Sendable {
    public var isOpen = false
    /// The latest ask to start somewhere. Between asks the panel follows the selected pane's directory.
    public var request: FilesRequest?

    public init() {}
}

/// What is selected in a window. One for the main window and one for Settings, each injected from `AppComposition`.
@MainActor
@Observable
public final class SelectionStore {
    public var route: AppRoute?
    /// A link from outside that does more than show something, waiting for a person to say yes.
    public var pendingLink: AppRoute?
    public var filesPanel = FilesPanelState()
    /// Where a host or a key goes, which is Settings rather than this window. Without it they are selected here, as in Settings itself.
    @ObservationIgnored public var onSettingsRoute: (@MainActor (AppRoute) -> Void)?

    public init(route: AppRoute? = nil) {
        self.route = route
    }

    public var selectedMachine: MachineID? {
        if case .host(let machine) = route { return machine }
        return nil
    }

    public var selectedKey: UUID? {
        if case .key(let id) = route { return id }
        return nil
    }

    /// Goes where a route says, each kind to where it lives now. A machine's files open the panel beside the machine, staying
    /// on what is shown if it is on that machine. A host or a key opens Settings.
    public func show(_ route: AppRoute) {
        switch route {
        case .files(let machine, let path):
            filesPanel.request = FilesRequest(machine: machine, path: path)
            filesPanel.isOpen = true
            if self.route?.liveMachine != machine { self.route = .machine(machine) }
        case .host, .key, .preferences:
            if let onSettingsRoute {
                onSettingsRoute(route)
            } else {
                self.route = route
            }
        default:
            self.route = route
        }
    }

    /// Follows a link the app trusts, which goes at once whatever it does. Returns false, and changes nothing, if it is not understood.
    @discardableResult
    public func open(_ url: URL) -> Bool {
        guard let route = AppRoute(url: url) else { return false }
        show(route)
        return true
    }

    /// Follows a link that came from outside the app, which anything on this device can send. Showing a list is harmless. Showing a pane
    /// attaches to it, which takes the terminal from whoever holds it, and listing files reads a machine, maybe a protected folder on
    /// this Mac. So those wait for a person; a link the app made itself uses `open`.
    @discardableResult
    public func openFromOutside(_ url: URL) -> Bool {
        guard let route = AppRoute(url: url) else { return false }
        if route.actsOnAMachine {
            pendingLink = route
        } else {
            show(route)
        }
        return true
    }

    public func confirmPendingLink() {
        if let pendingLink { show(pendingLink) }
        pendingLink = nil
    }

    /// Drops the selection if it points at something that was just removed.
    public func clear(ifSelected route: AppRoute) {
        if self.route == route { self.route = nil }
    }
}
