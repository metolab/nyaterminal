import SwiftUI
#if os(macOS)
import AppKit
#endif

/// A column's edge: a hairline, with a band either side of it that drags the column wider or narrower.
struct ColumnEdge: View {
    @Binding var width: Double
    /// Which way dragging makes the column wider: towards the trailing edge for a sidebar, the leading one for a panel on the right.
    let grows: HorizontalEdge
    let range: ClosedRange<Double>
    @State private var dragStart: Double?

    var body: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.1))
            .frame(width: 1)
            .overlay {
                Color.clear
                    .frame(width: 8)
                    .contentShape(Rectangle())
                    .nyaResizeCursor()
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { drag in
                                let start = dragStart ?? width
                                dragStart = start
                                let moved = grows == .trailing ? drag.translation.width : -drag.translation.width
                                width = min(range.upperBound, max(range.lowerBound, start + moved))
                            }
                            .onEnded { _ in dragStart = nil }
                    )
                    .accessibilityHidden(true)
            }
    }
}

extension View {
    /// The left-right arrows over a column's edge, on a Mac.
    func nyaResizeCursor() -> some View {
        #if os(macOS)
        onHover { inside in
            if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
        }
        #else
        self
        #endif
    }
}
