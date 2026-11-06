import Domain

/// Where a pane is in the session, as the JSON API last said.
enum EndpointPaneWhereabouts: Sendable, Hashable {
    case inTab(TabID, panesInTab: Int)
    case gone
}
