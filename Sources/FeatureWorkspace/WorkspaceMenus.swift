import DesignSystem
import Domain
import SwiftUI

/// `Commands` do not follow `@Observable`. A view keeps this in step, see `workspaceMenuBridge`.
@MainActor
public final class WorkspaceMenuState: ObservableObject {
    @Published var canCreateWorkspace = false
    @Published var canActOnWorkspace = false
    @Published var canActOnPane = false
    @Published var canNavigate = false
    @Published var canReload = false
    @Published var canShowFiles = false
    @Published var filesShown = false

    public init() {}
}

public extension View {
    func workspaceMenuBridge(model: WorkspaceModel, state: WorkspaceMenuState) -> some View {
        self
            .onChange(of: model.canCreateWorkspace, initial: true) { state.canCreateWorkspace = $1 }
            .onChange(of: model.canActOnWorkspace, initial: true) { state.canActOnWorkspace = $1 }
            .onChange(of: model.canActOnPane, initial: true) { state.canActOnPane = $1 }
            .onChange(of: model.canNavigate, initial: true) { state.canNavigate = $1 }
            .onChange(of: model.canReload, initial: true) { state.canReload = $1 }
            .onChange(of: model.canShowFiles, initial: true) { state.canShowFiles = $1 }
            .onChange(of: model.selection.filesPanel.isOpen, initial: true) { state.filesShown = $1 }
    }
}

/// The keyboard's way around: the same on a Mac and an iPad with a keyboard.
public struct WorkspaceMenus: Commands {
    private let model: WorkspaceModel
    @ObservedObject private var state: WorkspaceMenuState

    public init(model: WorkspaceModel, state: WorkspaceMenuState) {
        self.model = model
        self.state = state
    }

    public var body: some Commands {
        CommandMenu(L10n.text("menu.workspace")) {
            createAndRename
            Divider()
            panes
            Divider()
            going
            Divider()
            Button(L10n.text("menu.goAnywhere")) { model.openSwitcher() }
                .keyboardShortcut("k")
            let filesTitle = state.filesShown ? L10n.text("action.hideFiles") : L10n.text("action.showFiles")
            Button(filesTitle) { model.toggleFiles() }
                .keyboardShortcut("f", modifiers: [.command, .option])
                .disabled(!state.canShowFiles)
            // Reloading does what retrying did, and also for a machine that is online, as after herdr on it was updated.
            Button(L10n.text("menu.reload")) { model.reloadCurrentMachine() }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(!state.canReload)
        }
    }

    @ViewBuilder private var createAndRename: some View {
        Button(L10n.text("menu.newWorkspace")) { model.newWorkspace() }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            .disabled(!state.canCreateWorkspace)
        Button(L10n.text("menu.newTab")) { model.newTab() }
            .keyboardShortcut("t")
            .disabled(!state.canActOnWorkspace)
        Button(L10n.text("menu.renameTab")) { model.renameCurrentTab() }
            .keyboardShortcut("r")
            .disabled(!state.canActOnWorkspace)
        Button(L10n.text("menu.renameWorkspace")) { model.renameCurrentWorkspace() }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(!state.canActOnWorkspace)
        // A Mac has it in its File menu, as ⌘W, in place of the system's Close: see the app's `CloseCommands`.
        if !PlatformTraits.isMac {
            Button(L10n.text("menu.closeTab")) { model.closeCurrentTab() }
                .keyboardShortcut("w", modifiers: [.command, .option])
                .disabled(!state.canActOnWorkspace)
        }
        Button(L10n.text("menu.closeWorkspace")) { model.closeCurrentWorkspace() }
            .disabled(!state.canActOnWorkspace)
    }

    @ViewBuilder private var panes: some View {
        Button(L10n.text("menu.splitRight")) { model.splitCurrentPane(.right) }
            .keyboardShortcut("d")
            .disabled(!state.canActOnPane)
        Button(L10n.text("menu.splitDown")) { model.splitCurrentPane(.down) }
            .keyboardShortcut("d", modifiers: [.command, .shift])
            .disabled(!state.canActOnPane)
        Button(L10n.text("menu.closePane")) { model.closeCurrentPane() }
            .keyboardShortcut("w", modifiers: [.command, .shift])
            .disabled(!state.canActOnPane)
        Button(L10n.text("menu.renamePane")) { model.renameCurrentPane() }
            .keyboardShortcut("r", modifiers: [.command, .control])
            .disabled(!state.canActOnPane)
        Button(L10n.text("menu.movePaneForward")) { model.moveCurrentPane(by: 1) }
            .keyboardShortcut(.rightArrow, modifiers: [.command, .control, .shift])
            .disabled(!state.canActOnPane)
        Button(L10n.text("menu.movePaneBack")) { model.moveCurrentPane(by: -1) }
            .keyboardShortcut(.leftArrow, modifiers: [.command, .control, .shift])
            .disabled(!state.canActOnPane)
    }

    @ViewBuilder private var going: some View {
        Button(L10n.text("menu.nextPane")) { model.selectPane(offset: 1) }
            .keyboardShortcut(.rightArrow, modifiers: [.control, .shift])
            .disabled(!state.canNavigate)
        Button(L10n.text("menu.previousPane")) { model.selectPane(offset: -1) }
            .keyboardShortcut(.leftArrow, modifiers: [.control, .shift])
            .disabled(!state.canNavigate)
        Button(L10n.text("menu.nextTab")) { model.selectTab(offset: 1) }
            .keyboardShortcut("]", modifiers: [.command, .shift])
            .disabled(!state.canNavigate)
        Button(L10n.text("menu.previousTab")) { model.selectTab(offset: -1) }
            .keyboardShortcut("[", modifiers: [.command, .shift])
            .disabled(!state.canNavigate)
        Button(L10n.text("menu.nextWorkspace")) { model.selectWorkspace(offset: 1) }
            .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            .disabled(!state.canNavigate)
        Button(L10n.text("menu.previousWorkspace")) { model.selectWorkspace(offset: -1) }
            .keyboardShortcut(.upArrow, modifiers: [.command, .option])
            .disabled(!state.canNavigate)
        ForEach(1...9, id: \.self) { number in
            let text = String(number)
            Button(L10n.text("menu.goToWorkspace \(text)")) { model.selectWorkspace(number: number) }
                .keyboardShortcut(KeyEquivalent(Character(text)))
        }
    }
}
