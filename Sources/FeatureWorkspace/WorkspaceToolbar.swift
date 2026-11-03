import DesignSystem
import Domain
import MachineRuntime
import Navigation
import SwiftUI

/// iOS's tabs, in the navigation bar where a title would be: a segmented control, the system's own way to switch views in a toolbar.
/// A Mac has its own header (`WorkspaceHeaderToolbar`). A tab's actions are in the More menu and on the keyboard.
struct TabPicker: View {
    let machine: MachineSnapshot
    let workspace: Workspace
    let current: WorkspaceTab?
    let model: WorkspaceModel

    private var tabs: [WorkspaceTab] { machine.session?.tabs(in: workspace.id) ?? [] }

    var body: some View {
        Picker(L10n.text("workspace.tabs"), selection: selection) {
            ForEach(tabs) { tab in
                Text(verbatim: model.title(of: tab, on: machine)).tag(Optional(tab.id))
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        // What says a workspace is shown, on the one control that is always there with it.
        .accessibilityIdentifier("workspace.detail")
    }

    private var selection: Binding<TabID?> {
        Binding(
            get: { current?.id },
            set: { id in
                if let tab = tabs.first(where: { $0.id == id }) { model.select(tab: tab, on: machine.machine) }
            }
        )
    }

}

/// A new tab in the workspace shown, beside its tabs.
struct NewTabButton: View {
    let machine: MachineSnapshot
    let workspace: Workspace
    let model: WorkspaceModel

    var body: some View {
        Button {
            model.beginCreateTab(in: workspace.id, on: machine.machine)
        } label: {
            Label { Text(verbatim: L10n.text("action.newTab")) } icon: { Image(systemName: "plus") }
        }
        .disabled(!machine.acceptsCommands)
        .help(L10n.text("action.newTab"))
        .accessibilityIdentifier("workspace.newTab")
    }
}

/// Shows or hides the selected machine's files beside what the window shows.
public struct FilesToggleButton: View {
    private let selection: SelectionStore

    public init(selection: SelectionStore) {
        self.selection = selection
    }

    public var body: some View {
        let isOpen = selection.filesPanel.isOpen
        Button {
            // In and out alike: unanimated, the panel came in at once and went out sliding.
            withAnimation(.snappy) { selection.filesPanel.isOpen.toggle() }
        } label: {
            Label {
                Text(verbatim: L10n.text("action.files"))
            } icon: {
                Image(systemName: isOpen ? "folder.fill" : "folder")
            }
        }
        .help(isOpen ? L10n.text("action.hideFiles") : L10n.text("action.showFiles"))
        .accessibilityValue(Text(verbatim: isOpen ? L10n.text("files.shown") : L10n.text("files.hidden")))
        .accessibilityIdentifier("files.toggle")
    }
}
