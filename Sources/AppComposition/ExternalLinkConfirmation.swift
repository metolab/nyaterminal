import Domain
import HostCatalog
import Navigation
import SwiftUI

extension View {
    /// Asks before a link from outside the app does anything on a machine. See `SelectionStore.openFromOutside`.
    func externalLinkConfirmation(selection: SelectionStore, catalog: HostCatalog) -> some View {
        modifier(ExternalLinkConfirmation(selection: selection, catalog: catalog))
    }
}

private struct ExternalLinkConfirmation: ViewModifier {
    let selection: SelectionStore
    let catalog: HostCatalog

    func body(content: Content) -> some View {
        @Bindable var selection = selection
        content.alert(
            L10n.text("link.title"),
            isPresented: Binding(
                get: { selection.pendingLink != nil },
                set: { if !$0 { selection.pendingLink = nil } }
            ),
            presenting: selection.pendingLink
        ) { _ in
            Button(L10n.text("link.open")) { selection.confirmPendingLink() }
                .accessibilityIdentifier("link.confirm")
            Button(L10n.text("link.cancel"), role: .cancel) { selection.pendingLink = nil }
                .accessibilityIdentifier("link.cancel")
        } message: { route in
            Text(verbatim: message(for: route))
        }
    }

    /// Names only what this app knows, and what the link says stripped of anything that could pretend to be something else.
    private func message(for route: AppRoute) -> String {
        switch route {
        case .pane(let machine, let pane):
            let name = name(of: machine)
            let id = Self.shown(pane.rawValue)
            return L10n.text("link.pane \(name) \(id)")
        case .workspace(let machine, let workspace):
            let name = name(of: machine)
            let id = Self.shown(workspace.rawValue)
            return L10n.text("link.workspace \(name) \(id)")
        case .files(let machine, let path):
            let name = name(of: machine)
            let place = Self.shown(path ?? "~")
            return L10n.text("link.files \(name) \(place)")
        case .host, .key, .machine, .preferences:
            return ""
        }
    }

    private func name(of machine: MachineID) -> String {
        catalog.host(id: machine)?.name ?? L10n.text("link.unknownMachine")
    }

    /// At most a line of plain characters: this text is someone else's.
    private static func shown(_ text: String) -> String {
        let plain = text.unicodeScalars.filter {
            $0.value >= 0x20 && $0.value != 0x7F && !(0x202A...0x202E).contains($0.value)
                && !(0x2066...0x2069).contains($0.value)
        }
        return String(String.UnicodeScalarView(plain).prefix(200))
    }
}
