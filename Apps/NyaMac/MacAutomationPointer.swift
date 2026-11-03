#if DEBUG
import AppComposition
import AppKit

private struct AutomationWheelFailure: Error, CustomStringConvertible {
    var description: String { "a wheel event could not be made for the window" }
}

/// Where a cell of a pane's surface is, in its window. libghostty pads the grid by 4 points across and 2 down, see
/// `GhosttyRendererFactory`. The grid is whole cells, so the estimate is at most a cell's fraction off per row: scenarios
/// keep to the top third of a pane, where that stays well inside a cell.
@MainActor
struct AutomationPointer {
    let view: NSView
    let grid: AutomationGrid

    func point(_ column: Int, _ row: Int) -> NSPoint {
        let width = (view.bounds.width - 8) / CGFloat(max(grid.columns, 1))
        let height = (view.bounds.height - 4) / CGFloat(max(grid.rows, 1))
        let fromTop = 2 + (CGFloat(row) + 0.5) * height
        let fromLeft = 4 + (CGFloat(column) + 0.5) * width
        let local = NSPoint(x: fromLeft, y: view.isFlipped ? fromTop : view.bounds.height - fromTop)
        return view.convert(local, to: nil)
    }

    /// A wheel event can only be made through Core Graphics, in screen coordinates, with the window it is over named.
    func wheel(at column: Int, _ row: Int, notches: Int, in window: NSWindow) throws {
        let onScreen = window.convertPoint(toScreen: point(column, row))
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        guard let source = CGEvent(
            scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: Int32(-notches), wheel2: 0, wheel3: 0
        ) else { throw AutomationWheelFailure() }
        source.location = CGPoint(x: onScreen.x, y: top - onScreen.y)
        source.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.windowNumber))
        source.setIntegerValueField(
            .mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.windowNumber)
        )
        guard let event = NSEvent(cgEvent: source) else { throw AutomationWheelFailure() }
        if event.window === window {
            window.sendEvent(event)
            return
        }
        // Core Graphics names the window under that point on the screen, which can be another app's in front of this one. The view the
        // window's own hit test finds takes it then, as no gesture recognizer is involved in a wheel.
        let point = point(column, row)
        guard let hit = window.contentView?.superview?.hitTest(point) ?? window.contentView?.hitTest(point) else {
            throw AutomationWheelFailure()
        }
        hit.scrollWheel(with: event)
    }
}

/// One event of a gesture: its type and the cell under the pointer.
struct AutomationPointerStep {
    let type: NSEvent.EventType
    let column: Int
    let row: Int

    init(_ type: NSEvent.EventType, _ column: Int, _ row: Int) {
        self.type = type
        self.column = column
        self.row = row
    }
}

extension AutomationMouse {
    /// Each event in turn.
    var steps: [AutomationPointerStep] {
        switch self {
        case .click(let column, let row):
            [.init(.leftMouseDown, column, row), .init(.leftMouseUp, column, row)]
        case .rightClick(let column, let row):
            [.init(.rightMouseDown, column, row), .init(.rightMouseUp, column, row)]
        case .drag(let column, let fromRow, let toRow):
            [.init(.leftMouseDown, column, fromRow)] + (fromRow...toRow).map { .init(.leftMouseDragged, column, $0) }
                + [.init(.leftMouseUp, column, toRow)]
        case .wheelDown(let column, let row, _):
            [.init(.scrollWheel, column, row)]
        case .move(let column, let row):
            [.init(.mouseMoved, column, row)]
        }
    }

    var notches: Int {
        if case .wheelDown(_, _, let notches) = self { return notches }
        return 0
    }
}
#endif
