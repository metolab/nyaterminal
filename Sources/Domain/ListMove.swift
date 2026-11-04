import Foundation

/// A list's drag, as SwiftUI's `onMove` hands it over, said as what moves and what it goes before: offsets in the list before the
/// moved items are taken out, so the destination names the first item from there on that stays.
public enum ListMove {
    /// The items at `source`, in order, and the item they go before, or `nil` for the end.
    public static func resolve<ID>(
        _ source: IndexSet, toOffset destination: Int, in ids: [ID]
    ) -> (moved: [ID], before: ID?) {
        let moved = source.filter(ids.indices.contains).map { ids[$0] }
        let target = ids.indices.first { $0 >= destination && !source.contains($0) }.map { ids[$0] }
        return (moved, target)
    }
}
