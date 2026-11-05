import SwiftUI

#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Light or dark, as the app's windows are drawn now. A view knows its own better: this is for something with no view yet, such
/// as a pane about to be made.
public enum SystemAppearance {
    @MainActor public static func isDark() -> Bool {
        #if os(macOS)
        return NSApp?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        #else
        // The scene in front, which is the one a person is making a pane in.
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return (scene?.traitCollection ?? UITraitCollection.current).userInterfaceStyle == .dark
        #endif
    }
}

/// The system pasteboard.
public enum Clipboard {
    public static func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }

    public static func text() -> String? {
        #if os(macOS)
        NSPasteboard.general.string(forType: .string)
        #else
        UIPasteboard.general.string
        #endif
    }
}

public extension View {
    /// The look of the app's main list: a dense source list on a Mac, on its column's own colour, the native list on iOS.
    func nyaSidebarList() -> some View {
        #if os(macOS)
        // The small rows of a dense source list, as Mail's and Xcode's are by default, on the column's own colour rather than the
        // list's grey: the column is the window's, see `SidebarSplit`.
        self.listStyle(.sidebar).environment(\.sidebarRowSize, .small).scrollContentBackground(.hidden)
        #else
        self.listStyle(.insetGrouped)
        #endif
    }

    /// Settings' list of pages, as the Settings app has it: System Settings' sidebar on a Mac, cards of rows on iOS.
    func nyaSettingsSidebar() -> some View {
        #if os(macOS)
        self.listStyle(.sidebar)
        #else
        self.listStyle(.insetGrouped)
        #endif
    }

    /// The main window's tree of machines and workspaces: a Mac's source list as `nyaSidebarList`; on iOS a plain list, edge to edge
    /// without cards or lines, as dense as a finger allows. See `nyaTreeRow`.
    func nyaTreeList() -> some View {
        #if os(macOS)
        self.nyaSidebarList().nyaSidebarHoverScope()
        #else
        self.listStyle(.plain).environment(\.defaultMinListRowHeight, 40)
        #endif
    }

    /// A row of `nyaTreeList` on iOS: no separator, a slim margin, and a gap above a row that starts a group. Nothing on a Mac, whose
    /// source list lays its rows out itself.
    func nyaTreeRow(gapAbove: Bool) -> some View {
        #if os(macOS)
        self
        #else
        self.listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: gapAbove ? 12 : 4, leading: 12, bottom: 4, trailing: 16))
        #endif
    }

    /// A Mac's window toolbar in the terminal's colour, as one line with what is under it, or with `shown` false clear, for what is
    /// under it to go up to the window's top.
    func nyaTerminalToolbarBackground(shown: Bool = true) -> some View {
        #if os(macOS)
        self.toolbarBackground(Palette.terminalBackground, for: .windowToolbar)
            .toolbarBackground(shown ? .visible : .hidden, for: .windowToolbar)
        #else
        self
        #endif
    }

    /// Stripes on a table's rows, as the Finder's list has them. A Mac's only.
    func nyaAlternatingRows() -> some View {
        #if os(macOS)
        self.alternatingRowBackgrounds(.enabled)
        #else
        self
        #endif
    }

    /// A settings style form.
    func nyaForm() -> some View {
        self.formStyle(.grouped)
    }

    /// A field whose content is an identifier, not prose: no capitals, no corrections.
    func nyaPlainEntry() -> some View {
        #if os(macOS)
        self.autocorrectionDisabled()
        #else
        self.textInputAutocapitalization(.never).autocorrectionDisabled()
        #endif
    }

    /// A field holding a number.
    func nyaNumberEntry() -> some View {
        #if os(macOS)
        self.monospacedDigit()
        #else
        self.keyboardType(.numberPad).monospacedDigit()
        #endif
    }

    /// The title style of a pushed or detail screen.
    func nyaDetailTitle() -> some View {
        #if os(macOS)
        self
        #else
        self.navigationBarTitleDisplayMode(.inline)
        #endif
    }

    /// A line under a pushed screen's title, where the system has a place for it: iOS 26's navigation bar. Nothing elsewhere.
    @ViewBuilder func nyaSubtitle(_ text: String?) -> some View {
        #if os(iOS)
        if #available(iOS 26.0, *), let text {
            self.navigationSubtitle(text)
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// A screen whose toolbar carries its own controls where a title would be, such as a workspace's tabs. The title stays for
    /// the Window menu and VoiceOver, and is not drawn: the sidebar already says where this is.
    @ViewBuilder func nyaChromelessTitle() -> some View {
        #if os(macOS)
        if #available(macOS 15.0, *) {
            self.toolbar(removing: .title)
        } else {
            self
        }
        #else
        self.navigationBarTitleDisplayMode(.inline)
        #endif
    }

    /// At least the 44 points a finger needs, around a small icon or text. The pointer needs no such thing on a Mac, where it would only
    /// spread out a dense row.
    func nyaTouchTarget() -> some View {
        #if os(macOS)
        self
        #else
        self.frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        #endif
    }

    /// A sheet's size. A Mac sheet needs one, an iOS sheet sizes itself.
    func nyaSheetSize(width: CGFloat = 520, height: CGFloat = 560) -> some View {
        #if os(macOS)
        self.frame(minWidth: width, idealWidth: width, minHeight: height, idealHeight: height)
        #else
        self
        #endif
    }
}

/// The software keyboard.
public enum SoftwareKeyboard {
    /// Whoever has the keyboard lets it go. On a phone a sheet over a terminal would otherwise get it back from the terminal under it
    /// whenever one of the sheet's menus closed, since UIKit gives the keyboard back to whoever had it last. Nothing on a Mac.
    @MainActor public static func dismiss() {
        #if canImport(UIKit)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
    }
}

/// Hands its content whether the width is too small for side by side layouts: an iPhone in portrait, or an
/// iPad in a narrow window. A Mac window never is, since its minimum width is above that.
public struct CompactWidthReader<Content: View>: View {
    #if !os(macOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif
    private let content: (Bool) -> Content

    public init(@ViewBuilder content: @escaping (Bool) -> Content) {
        self.content = content
    }

    public var body: some View {
        #if os(macOS)
        content(false)
        #else
        content(sizeClass == .compact)
        #endif
    }
}

/// What differs by platform in where a list's add control goes.
public enum PlatformTraits {
    public static var isMac: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }
}

/// Picking several rows of a list. A Mac list always can, and on iOS it takes an edit mode.
public struct NyaEditButton: View {
    public init() {}

    public var body: some View {
        #if os(macOS)
        EmptyView()
        #else
        EditButton()
        #endif
    }
}

/// A sidebar row: it answers the pointer, and on a Mac it draws its own selection and is chosen by a press. The system's list
/// selection is blue while the list has the keyboard and grey once something else has it, and choosing a workspace gives the keyboard
/// to its terminal at once, so every press flashed blue and then went grey: this is one quiet grey, always. Behind the row as the list
/// lays it out, in the shape and place of the list's own selection (`SidebarSelection`), so that hovering and choosing light up the
/// same thing. On iOS the list selects, by the row's tag, and the pointer has the system's highlight.
private struct NyaSidebarRow: ViewModifier {
    let id: AnyHashable
    let isSelected: Bool
    let select: (() -> Void)?
    #if os(macOS)
    /// The list's, which says which one row is under the pointer (`SidebarHover`). A row outside a scope keeps its own.
    @Environment(\.nyaSidebarHover) private var listHover
    @Environment(\.nyaRowReorder) private var reorder
    @State private var ownHover = false

    /// Not while a row is dragged: the pointer is over the rows it passes, and Finder lights none of them.
    private var isHovering: Bool {
        guard reorder?.dragged == nil else { return false }
        return listHover.map { $0.row == id } ?? ownHover
    }

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onHover { inside in
                if let listHover, inside {
                    listHover.enter(id)
                } else if let listHover {
                    listHover.leave(id)
                } else {
                    ownHover = inside
                }
            }
            // A row folded away or gone under the pointer says nothing more.
            .onDisappear { listHover?.leave(id) }
            .onTapGesture { select?() }
            .listRowBackground(
                RoundedRectangle(cornerRadius: SidebarSelection.radius, style: .continuous)
                    .fill(Color.primary.opacity(isSelected ? 0.11 : isHovering ? 0.06 : 0))
                    .padding(.horizontal, SidebarSelection.inset)
                    .animation(.easeOut(duration: 0.12), value: isHovering)
            )
            .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
    #else
    func body(content: Content) -> some View {
        content.hoverEffect(.highlight)
    }
    #endif
}

/// Where a Mac's source list draws its selection inside a row: the row's full height, 10 points in from each side, with corners of
/// about 8. Measured on macOS 26 by drawing a selected row's `drawSelection(in:)` into a bitmap; the row background a list gives
/// a row spans the row exactly, so this lands where the selection does at every level of the outline.
enum SidebarSelection {
    static let inset: CGFloat = 10
    static let radius: CGFloat = 8
}

public extension View {
    /// A sidebar row `id`, selected or not, chosen by `select` on a Mac. See `NyaSidebarRow`; in a `nyaSidebarHoverScope`, `id` says
    /// which row the pointer is over.
    func nyaSidebarRow<ID: Hashable>(_ id: ID, isSelected: Bool, select: (() -> Void)? = nil) -> some View {
        modifier(NyaSidebarRow(id: AnyHashable(id), isSelected: isSelected, select: select))
    }
}

/// An edit mode of its own, for an `NyaEditButton` that is not inside a navigation stack, which is what usually holds one.
private struct NyaEditScope: ViewModifier {
    #if os(macOS)
    func body(content: Content) -> some View {
        content
    }
    #else
    @State private var mode: EditMode = .inactive

    func body(content: Content) -> some View {
        content.environment(\.editMode, $mode)
    }
    #endif
}

public extension View {
    func nyaEditScope() -> some View {
        modifier(NyaEditScope())
    }
}

/// A view of the platform's own kind.
#if os(macOS)
public typealias NyaPlatformView = NSView
#else
public typealias NyaPlatformView = UIView
#endif

public extension NyaPlatformView {
    /// What a screen reader calls this view.
    var nyaAccessibilityLabel: String? {
        get {
            #if os(macOS)
            accessibilityLabel()
            #else
            accessibilityLabel
            #endif
        }
        set {
            #if os(macOS)
            setAccessibilityLabel(newValue)
            #else
            accessibilityLabel = newValue
            #endif
        }
    }

    /// A name for finding the view again: `identifier` on a Mac, `accessibilityIdentifier` on iOS.
    var nyaIdentifier: String? {
        get {
            #if os(macOS)
            identifier?.rawValue
            #else
            accessibilityIdentifier
            #endif
        }
        set {
            #if os(macOS)
            identifier = newValue.map { NSUserInterfaceItemIdentifier($0) }
            #else
            accessibilityIdentifier = newValue
            #endif
        }
    }
}
