import DesignSystem
import Domain
import SwiftUI

public extension View {
    /// The sheets and dialogs of the workspace feature, for attaching at the root of a window.
    func workspacePresentations(model: WorkspaceModel) -> some View {
        modifier(WorkspacePresentations(model: model))
    }
}

struct WorkspacePresentations: ViewModifier {
    @Bindable var model: WorkspaceModel

    func body(content: Content) -> some View {
        content
            .sheet(item: $model.nameEntry) { entry in
                NameEntrySheet(entry: entry)
            }
            .sheet(item: $model.switcher) { switcher in
                SwitcherSheet(switcher: switcher)
            }
            .confirmationDialog(
                model.pendingClose?.title ?? "",
                isPresented: Binding(
                    get: { model.pendingClose != nil },
                    set: { if !$0 { model.pendingClose = nil } }
                ),
                titleVisibility: .visible,
                presenting: model.pendingClose
            ) { target in
                Button(L10n.text("action.close"), role: .destructive) {
                    Task { await model.confirmClose(target) }
                }
                .accessibilityIdentifier("close.confirm")
                Button(L10n.text("common.cancel"), role: .cancel) { model.pendingClose = nil }
                    .accessibilityIdentifier("close.cancel")
            } message: { target in
                let agents = String(target.agentCount)
                Text(verbatim: target.agentCount > 0
                    ? L10n.text("close.message.agents \(agents)") : L10n.text("close.message"))
            }
            .confirmationDialog(
                restartTitle,
                isPresented: Binding(
                    get: { model.pendingRestart != nil },
                    set: { if !$0 { model.pendingRestart = nil } }
                ),
                titleVisibility: .visible,
                presenting: model.pendingRestart
            ) { machine in
                Button(L10n.text("action.restartServer.confirm")) { Task { await model.confirmRestart(machine) } }
                    .accessibilityIdentifier("restart.confirm")
                Button(L10n.text("common.cancel"), role: .cancel) { model.pendingRestart = nil }
                    .accessibilityIdentifier("restart.cancel")
            } message: { _ in
                Text(verbatim: L10n.text("restart.message"))
            }
            .modifier(UpdateConfirmation(model: model))
            .alert(item: $model.alert) { alert in
                Alert(title: Text(verbatim: alert.title), message: Text(verbatim: alert.message))
            }
    }

    private var restartTitle: String {
        let snapshot = model.pendingRestart.flatMap { model.fleet.machine($0) }
        let name = snapshot?.name ?? ""
        if let snapshot, let installed = model.serverIsBehind(snapshot) {
            let version = installed.description
            return L10n.text("restart.title.updated \(version) \(name)")
        }
        return L10n.text("restart.title \(name)")
    }
}

/// Asks before `herdr update` runs on a machine.
private struct UpdateConfirmation: ViewModifier {
    @Bindable var model: WorkspaceModel

    func body(content: Content) -> some View {
        content.confirmationDialog(
            title,
            isPresented: Binding(get: { model.pendingUpdate != nil }, set: { if !$0 { model.pendingUpdate = nil } }),
            titleVisibility: .visible,
            presenting: model.pendingUpdate
        ) { machine in
            Button(L10n.text("action.updateHerdr.confirm")) { Task { await model.confirmUpdate(machine) } }
                .accessibilityIdentifier("update.confirm")
            Button(L10n.text("common.cancel"), role: .cancel) { model.pendingUpdate = nil }
                .accessibilityIdentifier("update.cancel")
        } message: { _ in
            Text(verbatim: L10n.text("update.message"))
        }
    }

    private var title: String {
        let name = model.pendingUpdate.flatMap { model.fleet.machine($0)?.name } ?? ""
        return L10n.text("update.title \(name)")
    }
}

struct NameEntrySheet: View {
    @Bindable var entry: NameEntryModel
    @FocusState private var isFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                TextField(L10n.text("name.field"), text: $entry.text)
                    .focused($isFocused)
                    .onSubmit { Task { await entry.confirm() } }
                    .accessibilityIdentifier("name.field")
                if entry.isCreating {
                    Text(verbatim: L10n.text("name.optional"))
                        .font(Typeface.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .nyaForm()
            .navigationTitle(entry.title)
            .nyaDetailTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("common.cancel")) { entry.cancel() }
                        .accessibilityIdentifier("name.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(entry.isCreating ? L10n.text("name.create") : L10n.text("name.rename")) {
                        Task { await entry.confirm() }
                    }
                    .disabled(!entry.canConfirm)
                    .accessibilityIdentifier("name.confirm")
                }
            }
        }
        .nyaSheetSize(width: 380, height: 180)
        .onAppear { isFocused = true }
    }
}
