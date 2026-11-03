import DesignSystem
import Domain
import MachineRuntime
import SwiftUI

/// A Mac's one line of chrome, as iTerm2's Minimal theme has it, in the system's most compact toolbar: the traffic lights, a
/// workspace's tabs flat beside them with the new-tab plus, then Files and More at the end, on the terminal's own colour. A line drawn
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

    var body: some ToolbarContent {
        ToolbarItem(placement: .navigation) { tabs }
        ToolbarItem(placement: .primaryAction) { actions }
    }

    var tabs: some View {
        HStack(spacing: Spacing.xSmall) {
            Color.clear.frame(width: leadingRoom, height: 1)
            HeaderTabs(machine: machine, workspace: workspace, current: tab, model: model,
                width: tabsWidth - HeaderTabs.plusWidth)
            NewTabButton(machine: machine, workspace: workspace, model: model)
                .buttonStyle(.borderless)
                .labelStyle(.iconOnly)
                .frame(width: HeaderTabs.plusWidth, height: 24)
                .nyaRecordsFrame("workspace.newTab")
            Spacer(minLength: 0)
        }
        .frame(width: max(tabsWidth + leadingRoom, 1), alignment: .leading)
    }

    var actions: some View {
        WorkspaceActions(machine: machine, workspace: workspace, tab: tab, pane: pane, model: model)
    }
}

/// Files and More.
struct WorkspaceActions: View {
    let machine: MachineSnapshot
    let workspace: Workspace
    let tab: WorkspaceTab?
    let pane: Pane?
    let model: WorkspaceModel

    var body: some View {
        HStack(spacing: Spacing.small) {
            FilesToggleButton(selection: model.selection)
                .nyaRecordsFrame("files.toggle")
            WorkspaceMoreMenu(machine: machine, workspace: workspace, tab: tab, pane: pane, model: model)
                .equatable()
                .menuIndicator(.hidden)
                .nyaRecordsFrame("workspace.more")
        }
        .buttonStyle(.borderless)
        .labelStyle(.iconOnly)
    }
}

/// The same, without the shared glass macOS 26 puts behind each item, since the tabs draw their own. A type of its own, chosen where a
/// view is: an availability check inside a toolbar's builder needs a symbol older systems do not have, and a Release build would not
/// link.
@available(macOS 26.0, iOS 26.0, *)
struct FlatWorkspaceHeaderToolbar: ToolbarContent {
    let header: WorkspaceHeaderToolbar

    var body: some ToolbarContent {
        ToolbarItem(placement: .navigation) { header.tabs }
            .sharedBackgroundVisibility(.hidden)
        // The toolbar puts items side by side from the start: this pushes Files and More to the end of the line, whatever the tabs take.
        ToolbarSpacer(.flexible)
        ToolbarItem(placement: .primaryAction) { header.actions }
            .sharedBackgroundVisibility(.hidden)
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

/// The tabs, flat: the current one on a faint tile, the others plain, a tile under the pointer. A herdr tab named by number shows its
/// pane's title, as `TabPicker` does.
struct HeaderTabs: View {
    let machine: MachineSnapshot
    let workspace: Workspace
    let current: WorkspaceTab?
    let model: WorkspaceModel
    /// The room for all of them: each takes an equal part, up to `widest`, so that with room they show their whole names.
    let width: CGFloat
    static let plusWidth: CGFloat = 26
    private static let widest: CGFloat = 320

    private var tabs: [WorkspaceTab] { machine.session?.tabs(in: workspace.id) ?? [] }

    var body: some View {
        HStack(spacing: Spacing.xSmall) {
            ForEach(tabs) { tab in
                HeaderTab(title: model.title(of: tab, on: machine), isCurrent: tab.id == current?.id, width: tabWidth) {
                    model.select(tab: tab, on: machine.machine)
                }
                .contextMenu { TabMenuItems(tab: tab, machine: machine, model: model) }
                .nyaRecordsFrame(tab.id == current?.id ? "tab.current" : "tab.other")
                .accessibilityIdentifier("tab.\(tab.label)")
            }
        }
        .accessibilityElement(children: .contain)
        // What says a workspace is shown, on the one control that is always there with it.
        .accessibilityIdentifier("workspace.detail")
    }

    private var tabWidth: CGFloat {
        guard !tabs.isEmpty else { return Self.widest }
        let spacing = Spacing.xSmall * CGFloat(tabs.count - 1)
        return max(60, min(Self.widest, (width - spacing) / CGFloat(tabs.count)))
    }

}

private struct HeaderTab: View {
    let title: String
    let isCurrent: Bool
    let width: CGFloat
    let select: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: select) {
            Text(verbatim: title)
                .font(Typeface.caption.weight(isCurrent ? .semibold : .regular))
                .foregroundStyle(isCurrent ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, Spacing.medium + 2)
                .frame(width: width, height: 24)
                .background {
                    RoundedRectangle(cornerRadius: Radius.small + 2, style: .continuous)
                        .fill(Color.primary.opacity(isCurrent ? 0.10 : isHovering ? 0.05 : 0))
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityAddTraits(isCurrent ? [.isButton, .isSelected] : .isButton)
    }
}
