import Domain
import Foundation

/// The list's order: by each host's position, which a move sets. See `SortKey`.
enum HostOrder {
    /// Every host with a position, and in order. Hosts without one go after the rest, in the order they are in: a new one, one from
    /// an older version on another device, or every host of a list from before positions.
    static func settled(_ hosts: [Domain.Host]) -> [Domain.Host] {
        var list = hosts
        let unplaced = list.indices.filter { list[$0].position == nil }
        // Open above, so there is always room.
        let keys = SortKey.run(unplaced.count, after: list.compactMap(\.position).max(), before: nil)
        for (index, key) in zip(unplaced, keys) { list[index].position = key }
        return list.sorted { $0.sortsBefore($1) }
    }

    /// `ids` before `target`, or at the end without one, keeping their order. Nothing changes for a move to where they already are.
    static func move(_ ids: [MachineID], before target: MachineID?, in list: inout [Domain.Host]) {
        let moving = Set(ids)
        let moved = list.filter { moving.contains($0.id) }
        guard !moved.isEmpty else { return }
        var rest = list.filter { !moving.contains($0.id) }
        let index = target.flatMap { target in rest.firstIndex { $0.id == target } } ?? rest.count
        var order = rest
        order.insert(contentsOf: moved, at: index)
        guard order.map(\.id) != list.map(\.id) else { return }
        let keys = SortKey.run(
            moved.count, after: index > 0 ? rest[index - 1].position : nil,
            before: index < rest.count ? rest[index].position : nil
        )
        guard keys.count == moved.count else {
            // No room between the neighbours: two devices gave them the same key. New keys for all, in the new order.
            let fresh = SortKey.run(order.count, after: nil, before: nil)
            for position in order.indices { order[position].position = fresh[position] }
            list = order
            return
        }
        var placed = moved
        for position in placed.indices { placed[position].position = keys[position] }
        rest.insert(contentsOf: placed, at: index)
        list = rest
    }
}
