import Foundation

// Where the terminal's cursor ends a frame, ported from herdr's `resolve_host_cursor_state`, `write_host_cursor_state`
// and `write_ime_anchor_cursor_state`.

extension EndpointVTEncoder {
    /// herdr's `HostCursorState`.
    struct HostCursor: Equatable {
        var position: Position
        var visible: Bool
        /// DECSCUSR parameter, 0 for the terminal's default.
        var shape: UInt8
    }

    /// herdr's `resolve_host_cursor_state`. A frame without a cursor still parks the hidden one on purpose, where the
    /// cursor last showed or else the bottom right, so an input method never anchors to whatever cell was painted last.
    static func hostCursor(_ cursor: EndpointCursor?, width: UInt16, height: UInt16,
                           lastVisible: Position?) -> HostCursor {
        // herdr's `clamp_cursor_position`.
        func clamped(_ column: UInt16, _ row: UInt16) -> Position {
            Position(column: min(column, width > 0 ? width - 1 : 0), row: min(row, height > 0 ? height - 1 : 0))
        }
        if let cursor {
            // herdr's `normalize_cursor_shape`: DECSCUSR stops at 6.
            let shape = cursor.shape <= 6 ? cursor.shape : 0
            return HostCursor(position: clamped(cursor.x, cursor.y), visible: cursor.visible, shape: shape)
        }
        let parked = lastVisible.map { clamped($0.column, $0.row) } ?? clamped(.max, .max)
        return HostCursor(position: parked, visible: false, shape: 0)
    }

    /// herdr's `write_host_cursor_state`: placed, shaped when the shape changed, then shown or kept hidden.
    static func writeHostCursor(_ host: HostCursor, lastShape: UInt8, to out: inout EndpointVTWriter) {
        out.moveCursor(column: Int(host.position.column), row: Int(host.position.row))
        if host.shape != lastShape {
            out.append("\u{1B}[")
            out.appendNumber(Int(host.shape))
            out.append(" q")
        }
        out.append(host.visible ? "\u{1B}[?25h" : "\u{1B}[?25l")
    }

    /// herdr's `write_ime_anchor_cursor_state`.
    static func writeIMEAnchor(_ host: HostCursor, to out: inout EndpointVTWriter) {
        out.moveCursor(column: Int(host.position.column), row: Int(host.position.row))
        out.append(host.visible ? "\u{1B}[?25h" : "\u{1B}[?25l")
    }
}
