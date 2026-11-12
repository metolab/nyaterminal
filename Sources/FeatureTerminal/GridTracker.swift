import Foundation
import TerminalBackend

/// Decides when a view's new size becomes a `terminal.resize`: only when it settled, only when usable, and only when
/// different from what the server was last told. Nothing is ever sent again to win a size back from another client.
@MainActor
final class GridResizer {
    private let debounce: Duration
    private let send: @MainActor (TerminalGrid) -> Void
    private let settledChanged: @MainActor () -> Void
    private var pending: Task<Void, Never>?
    private(set) var latest: TerminalGrid?
    /// How many times the view's size changed, for a scripted run to see a surface laid out once and not twice.
    private(set) var changes = 0
    /// The size once it has held still. An attach waits for this, or a view still being laid out starts the pane at a
    /// size nobody wants and resizes it straight after.
    private(set) var settled: TerminalGrid?
    private var sent: TerminalGrid?

    init(
        debounce: Duration, send: @escaping @MainActor (TerminalGrid) -> Void,
        settledChanged: @escaping @MainActor () -> Void = {}
    ) {
        self.debounce = debounce
        self.send = send
        self.settledChanged = settledChanged
    }

    /// A new attach told the server this size on its command line.
    func attached(with grid: TerminalGrid) {
        sent = grid
        cancel()
        flushIfChanged()
    }

    /// What the view reports, as often as it likes.
    func viewReported(_ grid: TerminalGrid) {
        guard grid.isUsable, grid != latest else { return }
        latest = grid
        changes += 1
        cancel()
        let delay = debounce
        pending = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.didSettle()
        }
    }

    private func didSettle() {
        settled = latest
        flushIfChanged()
        settledChanged()
    }

    /// With no stream there is nobody to tell. The next attach carries the size.
    func detached() {
        sent = nil
        cancel()
    }

    func cancel() {
        pending?.cancel()
        pending = nil
    }

    private func flushIfChanged() {
        guard let latest, let sent, latest != sent else { return }
        self.sent = latest
        send(latest)
    }
}

/// Turns scroll gestures into whole lines. Points are remembered until they add up to a line, so a slow trackpad
/// still moves, and a line is at most one row's height of movement.
struct ScrollAccumulator {
    private var pendingPoints: Double = 0

    /// A positive delta drags the content down, which reveals what is above: older lines.
    mutating func lines(forPoints delta: Double, rowHeight: Double) -> (TerminalScrollDirection, UInt16)? {
        guard rowHeight > 0 else { return nil }
        if pendingPoints != 0, (pendingPoints > 0) != (delta > 0) { pendingPoints = 0 }
        pendingPoints += delta
        let whole = (abs(pendingPoints) / rowHeight).rounded(.down)
        guard whole >= 1 else { return nil }
        let direction: TerminalScrollDirection = pendingPoints > 0 ? .older : .newer
        pendingPoints -= (pendingPoints > 0 ? whole : -whole) * rowHeight
        return (direction, UInt16(min(whole, Double(UInt16.max))))
    }

    /// A mouse wheel's notches, which have no sub-line part.
    static func lines(forNotches delta: Double, linesPerNotch: Double = 3) -> (TerminalScrollDirection, UInt16)? {
        let lines = (abs(delta) * linesPerNotch).rounded(.up)
        guard delta != 0, lines >= 1 else { return nil }
        return (delta > 0 ? .older : .newer, UInt16(min(lines, Double(UInt16.max))))
    }

    mutating func reset() {
        pendingPoints = 0
    }
}
