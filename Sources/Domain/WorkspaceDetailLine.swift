import Foundation

/// What a workspace's second line in the sidebar says. A default for every machine in Settings, and a choice of its own on a machine's
/// page, kept with the host.
public enum WorkspaceDetailLine: String, Hashable, Sendable, Codable, CaseIterable {
    /// The git branch of the directory the workspace is in.
    case branch
    /// The last parts of that directory.
    case directory
    /// The whole directory, from the root or `~`.
    case path
    /// The agent in the workspace, and what it is doing.
    case agent
    /// The title of the pane shown, which a shell or program sets.
    case title
    /// One line only.
    case none
}
