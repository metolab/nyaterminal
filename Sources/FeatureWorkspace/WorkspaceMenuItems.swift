import DesignSystem
import Domain
import MachineRuntime
import SwiftUI

/// The toolbar's menu, Equatable on what its items say and enable, and nothing else. A new body replaces the items of an open menu, and on
/// an iPad a tap landing during that goes nowhere: 7 tries in 25 with an agent's status changing, whose tab and workspace values change
/// with it, and none in 25 with nothing changing. What an item does when tapped reads the machine as it is then.
struct WorkspaceMoreMenu: View, Equatable {
    let machine: MachineSnapshot
    let workspace: Workspace
    let tab: WorkspaceTab?
    let pane: Pane?
    let model: WorkspaceModel

    nonisolated static func == (first: WorkspaceMoreMenu, second: WorkspaceMoreMenu) -> Bool {
        first.workspace.id == second.workspace.id && first.workspace.label == second.workspace.label
            && first.tab?.id == second.tab?.id && first.tab?.label == second.tab?.label
            && first.pane?.id == second.pane?.id
            && first.machine.machine == second.machine.machine
            && first.machine.acceptsCommands == second.machine.acceptsCommands
    }

    var body: some View {
        Menu {
            if let pane {
                Section(L10n.text("menu.section.pane")) { PaneActionItems(pane: pane, machine: machine, model: model) }
            }
            if let tab {
                Section(L10n.text("menu.section.tab")) { TabMenuItems(tab: tab, machine: machine, model: model) }
            }
            Section(L10n.text("menu.section.workspace")) {
                WorkspaceMenuItems(workspace: workspace, machine: machine, model: model)
            }
        } label: {
            Label { Text(verbatim: L10n.text("action.more")) } icon: { Image(systemName: "ellipsis.circle") }
        }
        .accessibilityIdentifier("workspace.more")
    }
}

struct TabMenuItems: View {
    let tab: WorkspaceTab
    let machine: MachineSnapshot
    let model: WorkspaceModel

    var body: some View {
        Group {
            Button(L10n.text("action.renameTab")) { model.beginRename(tab, on: machine.machine) }
                .accessibilityIdentifier("tab.rename")
            Button(L10n.text("action.moveLeft")) { Task { await model.moveTab(tab.id, by: -1, on: machine.machine) } }
                .accessibilityIdentifier("tab.moveLeft")
            Button(L10n.text("action.moveRight")) { Task { await model.moveTab(tab.id, by: 1, on: machine.machine) } }
                .accessibilityIdentifier("tab.moveRight")
            Divider()
            Button(L10n.text("action.closeTab"), role: .destructive) {
                model.requestClose(.tab(tab, on: model.latest(machine)))
            }
            .accessibilityIdentifier("tab.close")
        }
        .disabled(!machine.acceptsCommands)
    }
}

/// A machine's actions, in its row's menu.
struct MachineMenuItems: View {
    let machine: MachineSnapshot
    let model: WorkspaceModel

    var body: some View {
        Button(L10n.text("action.newWorkspace")) { model.beginCreateWorkspace(on: machine.machine) }
            .disabled(!machine.acceptsCommands)
            .accessibilityIdentifier("machines.menu.newWorkspace")
        Button(L10n.text("action.files")) { model.openFiles(machine.machine) }
            .accessibilityIdentifier("machines.menu.files")
        Button(L10n.text("action.reload")) { model.reload(machine.machine) }
            .accessibilityIdentifier("machines.menu.reload")
        Button(L10n.text("action.restartServer")) { model.requestRestart(machine.machine) }
            .disabled(!machine.acceptsCommands)
            .accessibilityIdentifier("machines.menu.restartServer")
        Button(L10n.text("action.updateHerdr")) { model.requestUpdate(machine.machine) }
            .disabled(machine.location?.binaryPath == nil || model.updatingBackend.contains(machine.machine))
            .accessibilityIdentifier("machines.menu.updateHerdr")
        Divider()
        Button(L10n.text("action.hostSettings")) { model.openHostSettings(machine.machine) }
            .accessibilityIdentifier("machines.menu.hostSettings")
    }
}

/// A workspace's actions, in whichever menu they appear.
struct WorkspaceMenuItems: View {
    let workspace: Workspace
    let machine: MachineSnapshot
    let model: WorkspaceModel

    var body: some View {
        Group {
            Button(L10n.text("action.rename")) { model.beginRename(workspace, on: machine.machine) }
                .accessibilityIdentifier("workspace.rename")
            Button(L10n.text("action.moveUp")) {
                Task { await model.moveWorkspace(workspace.id, by: -1, on: machine.machine) }
            }
            .accessibilityIdentifier("workspace.moveUp")
            Button(L10n.text("action.moveDown")) {
                Task { await model.moveWorkspace(workspace.id, by: 1, on: machine.machine) }
            }
            .accessibilityIdentifier("workspace.moveDown")
            Button(L10n.text("action.newTab")) { model.beginCreateTab(in: workspace.id, on: machine.machine) }
                .accessibilityIdentifier("workspace.newTab")
            Divider()
            Button(L10n.text("action.close"), role: .destructive) {
                model.requestClose(.workspace(workspace, on: model.latest(machine)))
            }
            .accessibilityIdentifier("workspace.close")
        }
        .disabled(!machine.acceptsCommands)
    }
}
