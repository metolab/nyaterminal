import SwiftUI

public extension EnvironmentValues {
    /// Whether the window shows its sidebar now.
    @Entry var nyaSidebarShown = true
    /// How wide the sidebar is, its edge included, and 0 when it is hidden: what a header running across the window leaves before the
    /// detail's part of it.
    @Entry var nyaSidebarWidth: CGFloat = 0
}

/// The widths a Mac's columns may have, and where each is kept for `@AppStorage`. The Files panel's are also an iPad inspector's.
public enum ColumnWidths {
    public static let sidebar: ClosedRange<Double> = 200...420
    public static let sidebarDefault = 260.0
    public static let panel: ClosedRange<Double> = 260...560
    public static let panelDefault = 340.0
    static let sidebarKey = "window.sidebarWidth"
    static let panelKey = "window.panelWidth"
}

/// A Mac's two columns, drawn here rather than by the system's split view: on macOS 26 that floats its sidebar as a panel of glass,
/// inset from the window with rounded corners, under a header that runs across it, and where the two met looked wrong. Here the sidebar
/// is flat against the window's edge, in the terminal's colour, with a line and the detail beside it, all under one header line. Its
/// edge drags it wider or narrower, and it can be hidden.
public struct SidebarSplit<Sidebar: View, Detail: View>: View {
    @Binding private var isSidebarShown: Bool
    @AppStorage(ColumnWidths.sidebarKey) private var width = ColumnWidths.sidebarDefault
    private let sidebar: Sidebar
    private let detail: Detail

    public init(
        isSidebarShown: Binding<Bool>, @ViewBuilder sidebar: () -> Sidebar, @ViewBuilder detail: () -> Detail
    ) {
        _isSidebarShown = isSidebarShown
        self.sidebar = sidebar()
        self.detail = detail()
    }

    public var body: some View {
        HStack(spacing: 0) {
            if isSidebarShown {
                sidebar
                    .frame(width: width)
                    .background(Palette.terminalBackground)
                    .nyaRecordsFrame("sidebar.column")
                    .transition(.move(edge: .leading))
                edge
            }
            detail.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .environment(\.nyaSidebarShown, isSidebarShown)
        .environment(\.nyaSidebarWidth, isSidebarShown ? width + 1 : 0)
    }

    private var edge: some View {
        ColumnEdge(width: $width, grows: .trailing, range: ColumnWidths.sidebar)
    }
}
