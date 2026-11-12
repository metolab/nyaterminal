import Domain
import Foundation
import Observation

/// A place a machine's files were asked to start at: a link, a pane's Files Here, or a path followed in a terminal. Each ask is new,
/// even to the same place.
public struct FilesRequest: Hashable, Sendable {
    public let machine: MachineID
    public let path: String?
    /// The browser was sent somewhere by itself, as to a path followed in a terminal, and stays where that took it.
    public let isFollowed: Bool
    /// The place it was asked at, whose browser it is for: another tab's has its own place to be.
    public let place: FilesPlace?
    public let id = UUID()

    public init(machine: MachineID, path: String?, isFollowed: Bool = false, place: FilesPlace? = nil) {
        self.machine = machine
        self.path = path
        self.isFollowed = isFollowed
        self.place = place
    }
}

/// Where the Files panel's being open is kept: each tab of each workspace has its own, as a browser's tab keeps its own sidebar,
/// and a machine's page, which has no tab, its own.
public enum FilesPlace: Hashable, Sendable {
    case tab(MachineID, TabID)
    case machine(MachineID)

    public var machine: MachineID {
        switch self {
        case .tab(let machine, _), .machine(let machine): machine
        }
    }
}

/// The Files panel beside whatever the window shows. It shows the selected machine's files, so it has no machine of its own.
public struct FilesPanelState: Hashable, Sendable {
    /// The places it is open in. Going to another tab shows it as that tab left it, and its browser where that tab left it.
    public var openPlaces: Set<FilesPlace> = []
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
    /// The place the window is at, for the Files panel: the tab shown, which only the workspace model knows. Asked as it is read, in
    /// a view's body, so that a tab chosen shows the panel as that tab has it in the same update, and its terminals are laid out once.
    @ObservationIgnored public var placeOfFiles: (@MainActor () -> FilesPlace?)?
    /// Where a host or a key goes, which is Settings rather than this window. Without it they are selected here, as in Settings itself.
    @ObservationIgnored public var onSettingsRoute: (@MainActor (AppRoute) -> Void)?

    public init(route: AppRoute? = nil) {
        self.route = route
    }

    /// Where the window is, for the Files panel: the tab shown, or with none the machine's page.
    public var filesPlace: FilesPlace? {
        placeOfFiles?() ?? route?.liveMachine.map(FilesPlace.machine)
    }

    /// Whether the Files panel is open where the window is now. Each tab has its own.
    public var isFilesOpen: Bool {
        get { filesPlace.map(filesPanel.openPlaces.contains) ?? false }
        set {
            guard let place = filesPlace else { return }
            if newValue {
                filesPanel.openPlaces.insert(place)
            } else {
                filesPanel.openPlaces.remove(place)
            }
        }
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
            // Where the window will be first: the panel opens there.
            if self.route?.liveMachine != machine { self.route = .machine(machine) }
            filesPanel.request = FilesRequest(machine: machine, path: path, place: filesPlace)
            isFilesOpen = true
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

    /// The panel for a machine whose browser was sent somewhere by itself: a path followed in one of its terminals.
    public func showFollowedFiles(on machine: MachineID) {
        if route?.liveMachine != machine { route = .machine(machine) }
        filesPanel.request = FilesRequest(machine: machine, path: nil, isFollowed: true, place: filesPlace)
        isFilesOpen = true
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
