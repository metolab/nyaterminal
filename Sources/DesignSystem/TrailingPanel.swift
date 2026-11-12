import SwiftUI

/// A panel on the window's trailing edge, a Mac's own like its sidebar (`SidebarSplit`): flat, in the terminal's colour, a hairline and
/// a dragging edge. The system's inspector column on macOS 26 is a panel of glass, and the window stopped for 250 to 450 ms each time it
/// opened, waiting on the window server for the glass's surfaces (measured, `RBLayer display` in `SharedSurfaceGroup::wait_for_allocations`).
///
/// Made on the first opening and kept, at its own width the whole time, so that it comes out whole: made anew each time, its parts came
/// in one after another, the path bar first. And only its place is animated, never a size: it slides in over the content, and only then
/// does the content make room, once, behind it; going, the content takes its room back first, behind it, and then it slides out.
/// Animating a width resized the terminals on every frame, which redraw at once (libghostty's `waitUntilCompleted`), and had the window
/// server make new surfaces for every frame's size: up to 370 ms of stalls on the way in.
///
/// Each place has its own (`place`, a tab): going to another, it is as that place has it at once, unanimated and in the same update,
/// so that the terminals there are laid out at their own width the first time, and not at the other place's first and then again.
public struct TrailingPanel<Content: View, Panel: View>: View {
    private let isShown: Bool
    /// Whether what it shows is there yet. The first opening waits for it, a moment at most, and then comes out anyway.
    private let isReady: Bool
    private let place: AnyHashable?
    /// The place `isIn` and `hasRoom` are for. Until they are this one's, the place's own is drawn.
    @State private var settledPlace: AnyHashable?
    @AppStorage(ColumnWidths.panelKey) private var width = ColumnWidths.panelDefault
    /// Built and waiting to come out for the first time.
    @State private var waiting: Task<Void, Never>?
    /// Made on the first opening, and kept: made at launch it would list files on a machine nobody had asked about.
    @State private var isBuilt = false
    /// Where it is: in, or out past the trailing edge. Animated.
    @State private var isIn = false
    /// Whether the content has made room for it, which happens when it is all the way in, and stops before it starts out.
    @State private var hasRoom = false
    private let content: Content
    private let panel: Panel

    /// The longest a first opening waits for what it shows.
    public static var readyWait: Duration { .milliseconds(500) }

    public init(
        isShown: Bool, isReady: Bool = true, place: AnyHashable? = nil, @ViewBuilder content: () -> Content,
        @ViewBuilder panel: () -> Panel
    ) {
        self.isShown = isShown
        self.isReady = isReady
        self.place = place
        self.content = content()
        self.panel = panel()
    }

    public var body: some View {
        // Just come to another place: drawn as it has it, in this update, before the state below catches up.
        let moved = place != settledPlace
        let isIn = moved ? isShown : self.isIn
        let hasRoom = moved ? isShown : self.hasRoom
        ZStack(alignment: .trailing) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.trailing, hasRoom ? width + 1 : 0)
            HStack(spacing: 0) {
                ColumnEdge(width: $width, grows: .leading, range: ColumnWidths.panel)
                Group { if isBuilt || (moved && isShown) { panel } else { Color.clear } }
                    .frame(width: width)
                    .frame(maxHeight: .infinity)
                    .background(Palette.terminalBackground)
            }
            .frame(width: width + 1)
            // Measured where it is drawn, so before it is moved.
            .nyaRecordsFrame("panel.column")
            .offset(x: isIn ? 0 : width + 1)
            .allowsHitTesting(isIn)
            .accessibilityHidden(!isIn)
        }
        // Whatever the change of place came with, a tab chosen with an animation say: nothing of this moves.
        .transaction { if moved { $0.animation = nil } }
        // Not clipped: out past the trailing edge the panel is past the window's, which shows none of it. Clipped, the detail
        // was cut below the toolbar, and a terminal that goes up under a clear toolbar lost its top 40 points to the window.
        .onChange(of: place, initial: true) { _, place in settle(at: place) }
        .onChange(of: isShown) { _, shown in
            // A change of place brings its own, shown at once (`settle`).
            if place == settledPlace { move(shown) }
        }
        .onChange(of: isReady) { _, ready in
            if ready, waiting != nil { comeOut() }
        }
    }

    /// At another place, as it has it, at once.
    private func settle(at place: AnyHashable?) {
        waiting?.cancel()
        waiting = nil
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if isShown { isBuilt = true }
            isIn = isShown
            hasRoom = isShown
            settledPlace = place
        }
    }

    private func move(_ shown: Bool) {
        guard shown else {
            waiting?.cancel()
            waiting = nil
            hasRoom = false
            withAnimation(.snappy) { isIn = false }
            return
        }
        // Built out of sight, and out once what it shows is there, so that it comes out whole: its header and path came first, and
        // the list under them a moment later, as its folder loaded. The first opening, or the first on another machine.
        let justBuilt = !isBuilt
        isBuilt = true
        guard isReady, !justBuilt else {
            waiting?.cancel()
            waiting = Task { @MainActor in
                try? await Task.sleep(for: isReady ? .zero : Self.readyWait)
                guard !Task.isCancelled else { return }
                comeOut()
            }
            return
        }
        comeOut()
    }

    private func comeOut() {
        waiting?.cancel()
        waiting = nil
        guard isShown else { return }
        withAnimation(.snappy) {
            isIn = true
        } completion: {
            // Not `isShown`, which is this copy's, from when it started: closed during the slide, room was made for no panel.
            if isIn { hasRoom = true }
        }
    }
}
