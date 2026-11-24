import Domain
import Foundation
import Navigation

/// One notification about one agent, as the system shows it.
public struct AgentNotice: Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable {
        case finished, blocked
    }

    /// `AgentKey.noticeID`: one per agent, so that a newer notice replaces the last.
    public let id: String
    public let kind: Kind
    /// The agent: "claude finished".
    public let title: String
    /// Where: the machine, the workspace and, when there are several, the tab.
    public let subtitle: String
    /// What: the pane's title, which an agent keeps to what it is doing, or its directory.
    public let body: String
    /// Notices from one workspace are grouped.
    public let thread: String
    /// The pane, when the notice was posted. Opening one goes to where the agent is by then, if the app still knows it.
    public let link: URL?
}

/// Whether the system lets this app show notifications.
public enum NoticePermission: Hashable, Sendable {
    /// Never asked: the system asks a person the first time.
    case undecided
    case allowed
    /// Turned off in System Settings, which is where it is turned on again.
    case denied
}

/// The system's notification center, as the Mac app gives it. Nothing else reaches the system: under test a stand-in does.
@MainActor
public protocol AgentNoticePosting: AnyObject {
    func permission() async -> NoticePermission
    /// Raises the system's prompt if the person was never asked. Returns what they chose, or what they chose before.
    func requestPermission() async -> NoticePermission
    func post(_ notice: AgentNotice) async
    func withdraw(_ ids: [String]) async
    /// A person opened a notice: its id, and its link. The app sets it.
    var onOpen: (@MainActor (String, URL?) -> Void)? { get set }
}
