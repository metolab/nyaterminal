import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Rows a person drags up or down to put them in another order, on a Mac: the row dims, a line shows where it will go, as in
/// Finder's sidebar, and it goes there when let go. A list's own `onMove` never began on a Mac here: a row that chooses itself with a
/// tap (`nyaSidebarRow`), or a link, takes the press before the table can start its drag. So the drag is the row's own gesture, and
/// where it lands is found from the rows' frames in their window, asked of AppKit while dragging, since a list hosts each of its
/// rows apart and SwiftUI's coordinate spaces do not reach across. iOS keeps its list's own move.
///
/// A container (`nyaReorderContainer`) holds one of these for the rows in it (`nyaReorderRow`), and draws the line.
@MainActor @Observable
public final class RowReorder {
    /// The row being dragged.
    public private(set) var dragged: AnyHashable?
    /// Where letting go would put it, and the line that shows it, in the container's coordinates from its top. `nil` while letting
    /// go would leave it where it is.
    private(set) var target: Target?

    struct Target: Equatable {
        let from: Int
        let to: Int
        let line: CGRect
    }

    #if os(macOS)
    private struct Entry {
        weak var view: NSView?
        let parent: AnyHashable?
    }

    /// Every view a row reported, since SwiftUI can make a row's replacement before the old one goes, and the old one's last update
    /// came after the new one's first, as `FrameRecorder` found: the one asked for is the one still in a window. A moved machine's
    /// row was the old one, out of the window, and could not be dragged again.
    @ObservationIgnored private var rows: [AnyHashable: [Entry]] = [:]
    @ObservationIgnored weak var container: NSView?
    #endif

    public init() {}

    #if os(macOS)
    /// A row's view, under the row it belongs to if any: a machine's workspaces belong to it, and the line after the last machine goes
    /// under its workspaces. A list reuses its rows' views, so a view is only ever one row's.
    func register(_ view: NSView, as id: AnyHashable, under parent: AnyHashable?) {
        for (other, entries) in rows where other != id && entries.contains(where: { $0.view === view }) {
            rows[other] = entries.filter { $0.view !== view }
        }
        var entries = rows[id, default: []].filter { $0.view != nil && $0.view !== view }
        entries.append(Entry(view: view, parent: parent))
        rows[id] = entries
    }

    private func frame(of id: AnyHashable) -> CGRect? {
        rows[id]?.reversed().lazy.compactMap { $0.view.flatMap(Self.frame) }.first
    }

    /// In the window's coordinates, which go up. `nil` for a view not in a window now.
    private static func frame(of view: NSView) -> CGRect? {
        guard view.window != nil, !view.isHiddenOrHasHiddenAncestor else { return nil }
        return view.convert(view.bounds, to: nil)
    }

    /// The row `id`, one of `siblings` in their order, pressed at `start` in its own coordinates and dragged by `translation`.
    func drag(_ id: AnyHashable, among siblings: [AnyHashable], from start: CGPoint, by translation: CGSize) {
        guard let from = siblings.firstIndex(of: id), let row = frame(of: id),
              let box = container.flatMap(Self.frame) else { return }
        if dragged != id { dragged = id }
        // The gesture's coordinates go down from the row's top, the window's up.
        let pointer = CGPoint(x: row.minX + start.x + translation.width, y: row.maxY - start.y - translation.height)
        let gap = siblings.firstIndex { frame(of: $0).map { $0.midY < pointer.y } ?? false } ?? siblings.count
        var next: Target?
        // Let go outside the list, as over the terminal, it stays where it was, as in Finder.
        if box.contains(pointer), gap != from, gap != from + 1, let line = line(at: gap, among: siblings) {
            next = Target(from: from, to: gap, line: CGRect(
                x: line.minX - box.minX, y: box.maxY - line.minY, width: line.width, height: 0
            ))
        }
        if target != next { target = next }
    }

    /// Along the top of the row at `gap`, or under the last row and what belongs to it. `minY` is the line's height in the window.
    private func line(at gap: Int, among siblings: [AnyHashable]) -> CGRect? {
        if siblings.indices.contains(gap), let next = frame(of: siblings[gap]) {
            return CGRect(x: next.minX, y: next.maxY, width: next.width, height: 0)
        }
        guard let last = siblings.last, let frame = frame(of: last) else { return nil }
        let under = rows.filter { $0.value.last?.parent == last }.keys.compactMap(self.frame(of:))
        let bottom = ([frame] + under).map(\.minY).min() ?? frame.minY
        return CGRect(x: frame.minX, y: bottom, width: frame.width, height: 0)
    }
    #endif

    /// Let go: where the row goes, as `onMove` has it, if anywhere.
    func drop() -> (from: Int, to: Int)? {
        defer { cancel() }
        return target.map { ($0.from, $0.to) }
    }

    /// A row's view went. If it was the dragged row's last, as when its machine lost its connection or was folded, the drag ends with
    /// it: its gesture will not say so, and the line stayed.
    func viewWent(_ id: AnyHashable) {
        #if os(macOS)
        // After this turn, when its replacement, if any, is in the window.
        DispatchQueue.main.async {
            if self.dragged == id, self.frame(of: id) == nil { self.cancel() }
        }
        #endif
    }

    func cancel() {
        if dragged != nil { dragged = nil }
        if target != nil { target = nil }
    }
}

public extension EnvironmentValues {
    @Entry var nyaRowReorder: RowReorder?
}

public extension View {
    /// Holds the rows of `nyaReorderRow` in it, and draws where a dragged one would go. On a Mac; nothing on iOS.
    func nyaReorderContainer() -> some View {
        modifier(ReorderContainer())
    }

    /// A row a person drags up or down among `siblings`, in a `nyaReorderContainer`, and `onMove` takes as a list's own move.
    /// `parent` is the row this one belongs to, if any. On a Mac; on iOS the list's `onMove` does it.
    func nyaReorderRow<ID: Hashable>(
        _ id: ID, in siblings: [ID], under parent: AnyHashable? = nil, isEnabled: Bool = true,
        onMove: @escaping (IndexSet, Int) -> Void
    ) -> some View {
        modifier(ReorderRow(
            id: AnyHashable(id), siblings: siblings.map(AnyHashable.init), parent: parent, isEnabled: isEnabled,
            onMove: onMove
        ))
    }
}

private struct ReorderContainer: ViewModifier {
    @State private var reorder = RowReorder()

    func body(content: Content) -> some View {
        #if os(macOS)
        content
            .environment(\.nyaRowReorder, reorder)
            .background { ContainerReporter(reorder: reorder) }
            .overlay(alignment: .topLeading) {
                if let line = reorder.target?.line {
                    // Laid out where it goes rather than offset, so that its frame is where it is drawn.
                    InsertionLine()
                        .frame(width: line.width)
                        .nyaRecordsFrame("reorder.line")
                        .padding(.leading, max(line.minX - InsertionLine.ring / 2, 0))
                        .padding(.top, max(line.minY - InsertionLine.ring / 2, 0))
                        .allowsHitTesting(false)
                }
            }
        #else
        content
        #endif
    }
}

/// Finder's: a ring where the row starts and a line on from it, in the accent colour.
private struct InsertionLine: View {
    static let ring: CGFloat = 7

    var body: some View {
        HStack(spacing: 0) {
            Circle().strokeBorder(Color.accentColor, lineWidth: 1.5).frame(width: Self.ring, height: Self.ring)
            Capsule().fill(Color.accentColor).frame(height: 2)
        }
        .frame(height: Self.ring)
    }
}

private struct ReorderRow: ViewModifier {
    let id: AnyHashable
    let siblings: [AnyHashable]
    let parent: AnyHashable?
    let isEnabled: Bool
    let onMove: (IndexSet, Int) -> Void
    @Environment(\.nyaRowReorder) private var reorder
    @GestureState private var isDragging = false

    func body(content: Content) -> some View {
        #if os(macOS)
        if let reorder {
            content
                .background { RowReporter(id: id, parent: parent, reorder: reorder) }
                .opacity(reorder.dragged == id ? 0.4 : 1)
                // Over the row's own tap, and only once the pointer has moved: a click still chooses the row.
                .highPriorityGesture(drag(reorder), including: isEnabled ? .all : .subviews)
                // A drag the system took away ends without `onEnded`.
                .onChange(of: isDragging) { _, now in if !now, reorder.dragged == id { reorder.cancel() } }
        } else {
            content
        }
        #else
        content
        #endif
    }

    #if os(macOS)
    private func drag(_ reorder: RowReorder) -> some Gesture {
        DragGesture(minimumDistance: 4)
            .updating($isDragging) { _, state, _ in state = true }
            .onChanged { value in
                reorder.drag(id, among: siblings, from: value.startLocation, by: value.translation)
            }
            .onEnded { _ in
                if let move = reorder.drop() { onMove(IndexSet(integer: move.from), move.to) }
            }
    }
    #endif
}

#if os(macOS)
/// Measures, and takes nothing, as `FrameRecorder`'s.
private final class PassThroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct RowReporter: NSViewRepresentable {
    let id: AnyHashable
    let parent: AnyHashable?
    let reorder: RowReorder

    func makeNSView(context: Context) -> PassThroughView {
        let view = PassThroughView()
        reorder.register(view, as: id, under: parent)
        return view
    }

    func updateNSView(_ view: PassThroughView, context: Context) {
        reorder.register(view, as: id, under: parent)
    }

    static func dismantleNSView(_ view: PassThroughView, coordinator: Coordinator) {
        coordinator.reorder?.viewWent(coordinator.id)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(id: id, reorder: reorder)
    }

    final class Coordinator {
        let id: AnyHashable
        weak var reorder: RowReorder?

        init(id: AnyHashable, reorder: RowReorder) {
            self.id = id
            self.reorder = reorder
        }
    }
}

private struct ContainerReporter: NSViewRepresentable {
    let reorder: RowReorder

    func makeNSView(context: Context) -> PassThroughView {
        let view = PassThroughView()
        reorder.container = view
        return view
    }

    func updateNSView(_ view: PassThroughView, context: Context) {
        reorder.container = view
    }
}
#endif
