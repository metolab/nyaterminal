import Domain
import Foundation

/// A place in the app that can be selected or linked to.
public enum AppRoute: Hashable, Sendable {
    /// A host's settings.
    case host(MachineID)
    case key(UUID)
    /// A machine's live state and workspaces.
    case machine(MachineID)
    case workspace(MachineID, WorkspaceID)
    /// A pane, wherever it is now. Pane ids are scoped to a server, so they come with their machine. This is
    /// where a link to a pane goes.
    case pane(MachineID, PaneID)
    /// A machine's files, starting from this directory if one is given.
    case files(MachineID, path: String?)
    /// The general page of Settings: the terminal, and where things are kept. Settings has a selection of its own.
    case preferences

    private static let scheme = "nyaterminal"

    /// Reads `nyaterminal://host/<uuid>`, `key/<uuid>`, `machine/<uuid>`, `workspace/<uuid>/<id>` or
    /// `pane/<uuid>/<id>`, or `files/<uuid>` with an optional `?path=`. Anything else is `nil`. Ids are percent-encoded, as
    /// they hold colons. A link can only go somewhere: it comes from outside, and must not be able to do anything.
    public init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme, let kind = url.host?.lowercased() else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard let first = parts.first, let id = UUID(uuidString: first) else { return nil }
        let machine = MachineID(rawValue: id)
        switch (kind, parts.count) {
        case ("host", 1): self = .host(machine)
        case ("key", 1): self = .key(id)
        case ("machine", 1): self = .machine(machine)
        case ("workspace", 2) where !parts[1].isEmpty: self = .workspace(machine, WorkspaceID(parts[1]))
        case ("pane", 2) where !parts[1].isEmpty: self = .pane(machine, PaneID(parts[1]))
        case ("files", 1):
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            self = .files(machine, path: query?.first { $0.name == "path" }?.value)
        default: return nil
        }
    }

    /// Going here does something on a machine: a workspace or pane shows a terminal, which attaches, and files list a directory.
    public var actsOnAMachine: Bool {
        switch self {
        case .workspace, .pane, .files: true
        case .host, .key, .machine, .preferences: false
        }
    }

    public var url: URL? {
        switch self {
        case .host(let machine): Self.link("host", machine.rawValue)
        case .key(let id): Self.link("key", id)
        case .machine(let machine): Self.link("machine", machine.rawValue)
        case .workspace(let machine, let id): Self.link("workspace", machine.rawValue, id.rawValue)
        case .pane(let machine, let id): Self.link("pane", machine.rawValue, id.rawValue)
        case .files(let machine, let path): Self.filesLink(machine, path: path)
        case .preferences: nil
        }
    }

    private static func link(_ kind: String, _ id: UUID, _ item: String? = nil) -> URL? {
        var text = "\(scheme)://\(kind)/\(id.uuidString)"
        if let item {
            var allowed = CharacterSet.urlPathAllowed
            allowed.remove("/")
            guard let encoded = item.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
            text += "/\(encoded)"
        }
        return URL(string: text)
    }

    private static func filesLink(_ machine: MachineID, path: String?) -> URL? {
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = "files"
        parts.path = "/\(machine.rawValue.uuidString)"
        if let path { parts.queryItems = [URLQueryItem(name: "path", value: path)] }
        return parts.url
    }

    /// Not shown by the main window itself: files go to the panel beside it, hosts, keys and preferences to Settings.
    public var livesElsewhere: Bool {
        switch self {
        case .files, .host, .key, .preferences: true
        case .machine, .workspace, .pane: false
        }
    }

    /// The machine this route is on, if it is a live one.
    public var liveMachine: MachineID? {
        switch self {
        case .machine(let machine), .workspace(let machine, _), .pane(let machine, _): machine
        case .host, .key, .files, .preferences: nil
        }
    }
}
