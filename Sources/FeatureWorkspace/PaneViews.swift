import DesignSystem
import Domain
import MachineRuntime
import SwiftUI

/// A tab's panes where the server has them. Position comes from the layout's cells, each pane stays the same
/// view while it moves, so that what it holds survives a split next to it.
struct TabLayoutView: View {
    let machine: MachineSnapshot
    let tab: WorkspaceTab
    let model: WorkspaceModel
    let surface: PaneSurfaceBuilder

    var body: some View {
        let session = machine.session
        let layout = session?.layout(of: tab.id)
        let selected = model.currentPane(in: tab, machine: machine)?.id
        let isAlone = (session?.panes(in: tab.id).count ?? 0) <= 1
        GeometryReader { proxy in
            ForEach(frames(layout: layout, session: session, in: proxy.size, isAlone: isAlone)) { placed in
                if let pane = session?.pane(placed.id) {
                    PaneCell(
                        machine: machine, pane: pane, isSelected: pane.id == selected, isAlone: isAlone, model: model,
                        surface: surface
                    )
                    .frame(width: placed.frame.width, height: placed.frame.height)
                    .position(x: placed.frame.midX, y: placed.frame.midY)
                }
            }
        }
        .padding(isAlone ? 0 : Spacing.xSmall)
    }

    private struct Placed: Identifiable {
        let id: PaneID
        let frame: CGRect
    }

    /// With no layout, one above the other. A zoomed tab shows its focused pane only, as the server does.
    private func frames(layout: TabLayout?, session: SessionSnapshot?, in size: CGSize, isAlone: Bool) -> [Placed] {
        let gap: CGFloat = isAlone ? 0 : 2
        guard let layout, !layout.panes.isEmpty, layout.area.width > 0, layout.area.height > 0 else {
            let panes = session?.panes(in: tab.id) ?? []
            let height = size.height / CGFloat(max(panes.count, 1))
            return panes.enumerated().map { index, pane in
                let frame = CGRect(x: 0, y: CGFloat(index) * height, width: size.width, height: height)
                return Placed(id: pane.id, frame: frame.insetBy(dx: gap, dy: gap))
            }
        }
        if layout.isZoomed, let focused = layout.focusedPane {
            return [Placed(id: focused, frame: CGRect(origin: .zero, size: size).insetBy(dx: gap, dy: gap))]
        }
        let scaleX = size.width / CGFloat(layout.area.width)
        let scaleY = size.height / CGFloat(layout.area.height)
        return layout.panes.map { frame in
            let rect = CGRect(
                x: CGFloat(frame.rect.column - layout.area.column) * scaleX,
                y: CGFloat(frame.rect.row - layout.area.row) * scaleY,
                width: CGFloat(frame.rect.width) * scaleX, height: CGFloat(frame.rect.height) * scaleY
            )
            return Placed(id: frame.pane, frame: rect.insetBy(dx: gap, dy: gap))
        }
    }
}

/// One pane in a layout. Beside others it has a slim header with its controls, and an outline that says which has the keyboard.
/// Alone in its tab it is only the terminal: the toolbar's menu has its actions.
struct PaneCell: View {
    let machine: MachineSnapshot
    let pane: Pane
    let isSelected: Bool
    let isAlone: Bool
    let model: WorkspaceModel
    let surface: PaneSurfaceBuilder

    var body: some View {
        if isAlone {
            // No container: one with a single child takes that child's identifier over, and the surface's is how it is found.
            terminal.background(Palette.insetSurface)
        } else {
            framed
        }
    }

    private var terminal: some View {
        surface.view(for: PaneSurfaceContext(
            machine: machine.machine, pane: pane, isSelected: isSelected, isLive: machine.acceptsCommands,
            showsWholeTab: true
        ))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var framed: some View {
        VStack(spacing: 0) {
            PaneHeader(machine: machine, pane: pane, model: model)
            Divider()
            terminal
        }
        .background(Palette.insetSurface, in: RoundedRectangle(cornerRadius: Radius.small))
        .overlay {
            RoundedRectangle(cornerRadius: Radius.small)
                .stroke(isSelected ? Palette.accentText : Color.primary.opacity(0.1), lineWidth: isSelected ? 2 : 1)
        }
        .contentShape(Rectangle())
        .onTapGesture { model.select(pane: pane, on: machine.machine) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: pane.displayTitle))
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .accessibilityIdentifier("pane.cell.\(pane.id.rawValue)")
    }
}

/// A pane's name and state, and the actions on it.
struct PaneHeader: View {
    let machine: MachineSnapshot
    let pane: Pane
    let model: WorkspaceModel

    var body: some View {
        HStack(spacing: Spacing.small) {
            if pane.agentName != nil { AgentStatusGlyph(status: pane.agentStatus) }
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: pane.displayTitle).font(Typeface.caption).lineLimit(1)
                if let agent = pane.agentName {
                    Text(verbatim: "\(agent) · \(pane.agentStatus.title)")
                        .font(Typeface.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: Spacing.small)
            PaneActions(machine: machine, pane: pane, model: model)
        }
        .padding(.horizontal, Spacing.medium)
        .padding(.vertical, PlatformTraits.isMac ? Spacing.xSmall : 0)
    }
}

/// A pane's menu, Equatable for the same reason as `WorkspaceMoreMenu`.
struct PaneMoreMenu: View, Equatable {
    let machine: MachineSnapshot
    let pane: Pane
    let model: WorkspaceModel

    nonisolated static func == (first: PaneMoreMenu, second: PaneMoreMenu) -> Bool {
        first.pane.id == second.pane.id && first.pane.displayTitle == second.pane.displayTitle
            && first.machine.machine == second.machine.machine
            && first.machine.acceptsCommands == second.machine.acceptsCommands
    }

    var body: some View {
        Menu {
            PaneMenuItems(pane: pane, machine: machine, model: model)
        } label: {
            Label { Text(verbatim: L10n.text("action.more")) } icon: { Image(systemName: "ellipsis") }
                .labelStyle(.iconOnly)
                .nyaTouchTarget()
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .buttonStyle(.borderless)
        .accessibilityIdentifier("pane.more.\(pane.id.rawValue)")
    }
}

/// Splitting and closing a pane. Starting an agent is not here, and it will not be.
struct PaneActions: View {
    let machine: MachineSnapshot
    let pane: Pane
    let model: WorkspaceModel

    var body: some View {
        HStack(spacing: Spacing.small) {
            action(
                L10n.text("action.splitRight"), symbol: "rectangle.split.2x1", id: "pane.splitRight.\(pane.id.rawValue)"
            ) {
                Task { await model.split(pane.id, .right, on: machine.machine) }
            }
            action(
                L10n.text("action.splitDown"), symbol: "rectangle.split.1x2", id: "pane.splitDown.\(pane.id.rawValue)"
            ) {
                Task { await model.split(pane.id, .down, on: machine.machine) }
            }
            PaneMoreMenu(machine: machine, pane: pane, model: model).equatable()
            action(L10n.text("action.closePane"), symbol: "xmark", id: "pane.close.\(pane.id.rawValue)") {
                model.requestClose(.pane(pane, on: machine))
            }
        }
        .disabled(!machine.acceptsCommands)
        // Four icons have to stay side by side with a title. Like a toolbar's, they stop growing.
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }

    private func action(
        _ label: String, symbol: String, id: String, perform: @escaping () -> Void
    ) -> some View {
        Button(action: perform) {
            Label { Text(verbatim: label) } icon: { Image(systemName: symbol) }
                .labelStyle(.iconOnly)
                .nyaTouchTarget()
        }
        .buttonStyle(.borderless)
        .help(label)
        .accessibilityIdentifier(id)
    }
}

/// Everything a pane can have done to it, for the toolbar's menu when its header is not shown.
struct PaneActionItems: View {
    let pane: Pane
    let machine: MachineSnapshot
    let model: WorkspaceModel

    var body: some View {
        Button(L10n.text("action.splitRight")) { Task { await model.split(pane.id, .right, on: machine.machine) } }
            .accessibilityIdentifier("pane.menu.splitRight")
        Button(L10n.text("action.splitDown")) { Task { await model.split(pane.id, .down, on: machine.machine) } }
            .accessibilityIdentifier("pane.menu.splitDown")
        PaneMenuItems(pane: pane, machine: machine, model: model)
        Button(L10n.text("action.closePane"), role: .destructive) {
            model.requestClose(.pane(pane, on: model.latest(machine)))
        }
        .accessibilityIdentifier("pane.menu.close")
    }
}

/// Naming a pane and moving it among its tab's panes.
struct PaneMenuItems: View {
    let pane: Pane
    let machine: MachineSnapshot
    let model: WorkspaceModel

    var body: some View {
        Button(L10n.text("action.renamePane")) { model.beginRename(pane, on: machine.machine) }
            .accessibilityIdentifier("pane.rename")
        Button(L10n.text("action.movePaneBack")) { Task { await model.movePane(pane, by: -1, on: machine.machine) } }
            .accessibilityIdentifier("pane.moveBack")
        Button(L10n.text("action.movePaneForward")) { Task { await model.movePane(pane, by: 1, on: machine.machine) } }
            .accessibilityIdentifier("pane.moveForward")
        Button(L10n.text("action.filesHere")) { model.openFiles(machine.machine, from: pane) }
            .accessibilityIdentifier("pane.files")
    }
}
