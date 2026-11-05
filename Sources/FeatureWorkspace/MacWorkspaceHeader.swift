import DesignSystem
import Domain
import MachineRuntime
import SwiftUI

/// A Mac's one line of chrome, as iTerm2's Minimal theme has it, in the system's most compact toolbar: the traffic lights, a
/// workspace's tabs in a capsule beside them with the new-tab plus, then Files and More at the end, on the terminal's own colour. A line drawn
/// by hand in a hidden title bar's band looked the same and could not be pressed, as AppKit keeps presses there for the title bar.
struct WorkspaceHeaderToolbar: ToolbarContent {
    let machine: MachineSnapshot
    let workspace: Workspace
    let tab: WorkspaceTab?
    let pane: Pane?
    let model: WorkspaceModel
    /// What the tabs' item takes of the line, so that the tabs spread out as far as there is room and the buttons sit at its end. A
    /// toolbar sizes each item to fit and puts them side by side; one this wide fills the line.
    let tabsWidth: CGFloat
    /// Room before the tabs, so that they start where the terminals do, past the sidebar's edge.
    let leadingRoom: CGFloat
    /// Whether there is a line of tabs at all. A workspace with one tab, or none, has no line: its terminal goes up to the window's
    /// top, with Files and More floating over it, and New Tab is in More.
    let showsTabs: Bool

    var body: some ToolbarContent {
        if showsTabs {
            ToolbarItem(placement: .navigation) { tabs }
        }
        ToolbarItem(placement: .primaryAction) { actions }
    }

    var tabs: some View {
        HStack(spacing: Spacing.xSmall) {
            Color.clear.frame(width: leadingRoom, height: 1)
            HeaderTabs(machine: machine, workspace: workspace, current: tab, model: model,
                width: tabsWidth - HeaderTabs.plusWidth - Spacing.xSmall)
            NewTabButton(machine: machine, workspace: workspace, model: model)
                .buttonStyle(.borderless)
                .labelStyle(.iconOnly)
                .frame(width: HeaderTabs.plusWidth, height: HeaderTabs.plusWidth)
                .background { TabCapsule() }
                .contentShape(Circle())
                .nyaRecordsFrame("workspace.newTab")
            Spacer(minLength: 0)
        }
        .frame(width: max(tabsWidth + leadingRoom, 1), alignment: .leading)
    }

    var actions: WorkspaceActions {
        WorkspaceActions(machine: machine, workspace: workspace, tab: tab, pane: pane, model: model)
    }
}

/// Files and More, flat beside the tabs.
struct WorkspaceActions: View {
    let machine: MachineSnapshot
    let workspace: Workspace
    let tab: WorkspaceTab?
    let pane: Pane?
    let model: WorkspaceModel

    var body: some View {
        HStack(spacing: Spacing.small) {
            files
            more
        }
        .buttonStyle(.borderless)
        .labelStyle(.iconOnly)
    }

    var files: some View {
        FilesToggleButton(selection: model.selection)
            .nyaRecordsFrame("files.toggle")
    }

    var more: some View {
        WorkspaceMoreMenu(machine: machine, workspace: workspace, tab: tab, pane: pane, model: model)
            .equatable()
            .menuIndicator(.hidden)
            .nyaRecordsFrame("workspace.more")
    }
}

/// The same, without the shared glass macOS 26 puts behind each item, since the tabs draw their own. A type of its own, chosen where a
/// view is: an availability check inside a toolbar's builder needs a symbol older systems do not have, and a Release build would not
/// link.
@available(macOS 26.0, iOS 26.0, *)
struct FlatWorkspaceHeaderToolbar: ToolbarContent {
    let header: WorkspaceHeaderToolbar

    var body: some ToolbarContent {
        if header.showsTabs {
            ToolbarItem(placement: .navigation) { header.tabs }
                .sharedBackgroundVisibility(.hidden)
        }
        // The toolbar puts items side by side from the start: this pushes Files and More to the end of the line, whatever the tabs take.
        ToolbarSpacer(.flexible)
        if header.showsTabs {
            ToolbarItem(placement: .primaryAction) { header.actions }
                .sharedBackgroundVisibility(.hidden)
        } else {
            // Over a terminal's text, with no line under them, the buttons keep the system's glass, to be seen: each its own item in the
            // system's style, which sizes them and their glass with room around the symbol. One item holding both, borderless, had its
            // glass drawn tight around the two symbols.
            ToolbarItemGroup(placement: .primaryAction) {
                header.actions.files.labelStyle(.iconOnly)
                header.actions.more.labelStyle(.iconOnly)
            }
        }
    }
}

extension View {
    /// The header as the toolbar, flat where the system has glass behind items.
    @ViewBuilder func workspaceHeader(_ header: WorkspaceHeaderToolbar) -> some View {
        if #available(macOS 26.0, iOS 26.0, *) {
            toolbar { FlatWorkspaceHeaderToolbar(header: header) }
        } else {
            toolbar { header }
        }
    }
}

/// The tabs in one capsule, as macOS 26 groups a toolbar's controls: the current one a filled pill in it, a fainter one under the
/// pointer, and each with its agent's state as a dot before its name, as the sidebar has a workspace's. Flat on the terminal's colour
/// they were hard to tell from it. A herdr tab named by number shows its pane's title, as `TabPicker` does.
struct HeaderTabs: View {
    let machine: MachineSnapshot
    let workspace: Workspace
    let current: WorkspaceTab?
    let model: WorkspaceModel
    /// The room for all of them: each takes an equal part, up to `widest`, so that with room they show their whole names.
    let width: CGFloat
    static let plusWidth: CGFloat = 30
    private static let widest: CGFloat = 220
    /// Between the capsule's edge and the pills in it.
    static let rim: CGFloat = 3
    private static let spacing: CGFloat = 2

    private var tabs: [WorkspaceTab] { machine.session?.tabs(in: workspace.id) ?? [] }

    var body: some View {
        HStack(spacing: Self.spacing) {
            ForEach(tabs) { tab in
                HeaderTab(
                    title: model.title(of: tab, on: machine), status: tab.agentStatus, isCurrent: tab.id == current?.id,
                    width: tabWidth, canClose: machine.acceptsCommands,
                    select: { model.select(tab: tab, on: machine.machine) },
                    close: { model.requestClose(.tab(tab, on: model.latest(machine))) }
                )
                .contextMenu { TabMenuItems(tab: tab, machine: machine, model: model) }
                .nyaRecordsFrame(tab.id == current?.id ? "tab.current" : "tab.other")
                .accessibilityIdentifier("tab.\(tab.label)")
            }
        }
        .padding(Self.rim)
        .background { TabCapsule() }
        .accessibilityElement(children: .contain)
        // What says a workspace is shown, on the one control that is always there with it.
        .accessibilityIdentifier("workspace.detail")
    }

    private var tabWidth: CGFloat {
        guard !tabs.isEmpty else { return Self.widest }
        let room = width - Self.rim * 2 - Self.spacing * CGFloat(tabs.count - 1)
        return max(60, min(Self.widest, room / CGFloat(tabs.count)))
    }
}

/// The capsule the tabs sit in, and New Tab's circle beside it: a faint fill with a hairline, as a toolbar's glass group has it.
struct TabCapsule: View {
    var body: some View {
        Capsule(style: .continuous)
            .fill(Color.primary.opacity(0.06))
            .overlay { Capsule(style: .continuous).strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5) }
            .shadow(color: .black.opacity(0.06), radius: 1, y: 0.5)
    }
}

/// A tab: its state and name, and under the pointer the button that closes it, at its start as Safari's and iTerm2's have it.
private struct HeaderTab: View {
    let title: String
    let status: AgentStatus
    let isCurrent: Bool
    let width: CGFloat
    let canClose: Bool
    let select: () -> Void
    let close: () -> Void
    @State private var isHovering = false

    /// What an agent is doing, or nothing: an idle tab and one with no agent look the same, as herdr's tab bar has them.
    private var showsStatus: Bool { status == .working || status == .blocked || status == .done }

    var body: some View {
        Button(action: select) {
            HStack(spacing: 5) {
                if showsStatus {
                    Circle().fill(status.color).frame(width: 6, height: 6).accessibilityHidden(true)
                }
                Text(verbatim: title)
                    .font(Typeface.caption.weight(isCurrent ? .semibold : .regular))
                    .foregroundStyle(isCurrent ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            // Room for the close button at either side, so that the name stays centred and never runs under it.
            .padding(.horizontal, Self.closeRoom)
            .frame(width: width, height: 24)
            .background {
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(isCurrent ? 0.14 : isHovering ? 0.06 : 0))
                    .animation(.easeOut(duration: 0.12), value: isHovering)
            }
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .overlay(alignment: .leading) {
            if isHovering && canClose { closeButton }
        }
        .onHover { isHovering = $0 }
        .help(title)
        .accessibilityValue(Text(verbatim: showsStatus ? status.title : ""))
        .accessibilityAddTraits(isCurrent ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(named: Text(verbatim: L10n.text("action.closeTab"))) { if canClose { close() } }
    }

    private var closeButton: some View {
        TabCloseButton(action: close)
            .padding(.leading, 4)
            .help(L10n.text("action.closeTab"))
            .accessibilityLabel(Text(verbatim: L10n.text("action.closeTab")))
            .nyaRecordsFrame(isCurrent ? "tab.current.close" : "tab.other.close")
            .accessibilityIdentifier("tab.closeButton")
    }

    private static let closeRoom: CGFloat = 22
}

/// The system's small close mark: thin, in a circle that shows only under the pointer.
private struct TabCloseButton: View {
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(isHovering ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .frame(width: 16, height: 16)
                .background(Circle().fill(Color.primary.opacity(isHovering ? 0.12 : 0)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

/// How far a Mac's tabs spread, kept for the whole window rather than by each workspace's view: one made anew, on going to another
/// workspace or machine, started from nothing, and its tabs were squeezed for a moment before they spread out again.
@MainActor @Observable
final class HeaderTabsRoom {
    private(set) var width: CGFloat = 80
    @ObservationIgnored private var growing: Task<Void, Never>?

    /// Narrower at once, wider only once the window has settled. A toolbar whose items ask for more room than it has moves one into its
    /// overflow and was slow to bring it back: showing the sidebar takes room from the line before the column is narrower, and the tabs
    /// went missing for a few presses.
    func settle(_ room: CGFloat) {
        growing?.cancel()
        if room <= width {
            width = room
            return
        }
        growing = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            self.width = room
        }
    }
}
