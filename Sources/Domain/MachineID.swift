import Foundation

/// Identifies one machine. Pane, tab and workspace IDs are scoped to a server, so they are
/// always paired with this.
public struct MachineID: Hashable, Sendable, Codable {
    public let rawValue: UUID

    public init(rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }
}
