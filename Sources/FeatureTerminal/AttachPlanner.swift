import Foundation

/// One pane's claim on a control stream.
struct AttachClaim: Hashable, Sendable {
    let key: TerminalPaneKey
    let isSelected: Bool
    let isVisible: Bool
    /// Hidden, and within the grace period, so it would like to keep what it has.
    let isWithinGrace: Bool
    /// Larger is more recent. A person asking to attach makes it the newest.
    let lastActive: UInt64
}

/// Who gets a stream on one machine. A pure function over the claims, so that the limit is easy to believe.
enum AttachPlanner {
    /// The keys that should have a stream: the selected pane, then what is on screen, then what just left it, newest
    /// first in each group, up to `limit`. A pane past its grace period claims nothing.
    static func plan(_ claims: [AttachClaim], limit: Int) -> Set<TerminalPaneKey> {
        let ranked = claims
            .filter { $0.isVisible || $0.isWithinGrace }
            .sorted { first, second in
                if first.rank != second.rank { return first.rank < second.rank }
                return first.lastActive > second.lastActive
            }
        return Set(ranked.prefix(max(limit, 0)).map(\.key))
    }
}

private extension AttachClaim {
    var rank: Int {
        if isVisible { return isSelected ? 0 : 1 }
        return 2
    }
}
