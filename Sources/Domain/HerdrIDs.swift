import Foundation

/// A workspace's id on one server. Pair it with a `MachineID` to identify it across machines.
public struct WorkspaceID: RawRepresentable, Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }
}

/// A tab's id on one server.
public struct TabID: RawRepresentable, Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }
}

/// A pane's id on one server. It changes if the pane moves to another workspace.
public struct PaneID: RawRepresentable, Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }
}

/// The terminal running in a pane. It stays the same when the pane moves.
public struct TerminalID: RawRepresentable, Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }
}

/// A workspace anywhere in the fleet.
public struct WorkspaceReference: Hashable, Sendable, Codable {
    public let machine: MachineID
    public let workspace: WorkspaceID

    public init(machine: MachineID, workspace: WorkspaceID) {
        self.machine = machine
        self.workspace = workspace
    }
}

/// What an agent is doing. A status this build does not know reads as `unknown`.
public enum AgentStatus: String, Hashable, Sendable, Codable, CaseIterable {
    case idle, working, blocked, done, unknown

    public init(wireValue: String?) {
        self = wireValue.flatMap(AgentStatus.init(rawValue:)) ?? .unknown
    }
}

/// Which side of a pane a split opens on.
public enum SplitDirection: String, Hashable, Sendable, Codable, CaseIterable {
    case right, down
}
