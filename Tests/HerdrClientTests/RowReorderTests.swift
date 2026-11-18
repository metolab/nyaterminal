import AppKit
@testable import DesignSystem
import Testing

/// Where a dragged sidebar row would go, found from the rows' views in their window. herdr's workspace ids are a server's own, so two
/// machines both have a `w1`: a row found by its id alone could be the other machine's, and the line went to its machine's first or
/// last row, or into the other machine's.
@MainActor
@Suite(.serialized) struct RowReorderTests {
    private static let width: CGFloat = 200
    private static let pitch: CGFloat = 20

    /// A window whose content is the container, with `count` rows from the top down, each `pitch` high. Never shown.
    private func window(rows count: Int) -> (NSWindow, rows: [NSView]) {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let height = CGFloat(count) * Self.pitch
        let window = NSWindow(
            contentRect: CGRect(x: -30_000, y: 40, width: Self.width, height: height), styleMask: [.borderless],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        let content = NSView(frame: CGRect(x: 0, y: 0, width: Self.width, height: height))
        window.contentView = content
        // The window's coordinates go up: the first row is at the top.
        let rows = (0..<count).map { index in
            let row = NSView(frame: CGRect(
                x: 0, y: height - CGFloat(index + 1) * Self.pitch, width: Self.width, height: Self.pitch
            ))
            content.addSubview(row)
            return row
        }
        return (window, rows)
    }

    /// Machine A with w1, w2, w3, then machine B with w1, w2, whose rows the list updated last.
    @Test func aWorkspaceFindsItsOwnMachinesRowsNotAnotherMachinesWithTheSameIDs() throws {
        let (window, views) = window(rows: 7)
        defer { window.close() }
        let reorder = RowReorder()
        reorder.container = window.contentView
        let machines = ["A", "B"].map { RowReorder.Key(parent: nil, id: $0) }
        let onA = ["w1", "w2", "w3"].map { RowReorder.Key(parent: machines[0].id, id: $0) }
        let onB = ["w1", "w2"].map { RowReorder.Key(parent: machines[1].id, id: $0) }
        for (key, view) in zip(machines.prefix(1) + onA + machines.suffix(1) + onB, views) {
            reorder.register(view, as: key)
        }

        // A's w3 pressed 10 points down from its top and dragged 25 points up, so just above the middle of A's w2.
        reorder.drag(onA[2], among: onA, from: CGPoint(x: 10, y: 10), by: CGSize(width: 0, height: -25))
        let target = try #require(reorder.target)
        #expect(target.from == 2)
        #expect(target.to == 1, "between A's w1 and w2")
        // A's w2 starts two rows down from the container's top.
        #expect(target.line.minY == 2 * Self.pitch, "the line along the top of A's w2, not in B")
        #expect(reorder.drop()?.to == 1)

        // B's w2 dragged up over B's w1: only it is dimmed, and the line is in B.
        reorder.drag(onB[1], among: onB, from: CGPoint(x: 10, y: 10), by: CGSize(width: 0, height: -25))
        #expect(reorder.dragged == onB[1] && reorder.dragged != onA[1], "A's w2 is not dimmed with it")
        #expect(reorder.target?.to == 0)
        #expect(reorder.target?.line.minY == 5 * Self.pitch, "along the top of B's w1")
    }
}
