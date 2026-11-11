import DesignSystem
import SwiftUI

extension View {
    /// The browser's dialogs and sheets.
    func filePresentations(model: FileBrowserModel) -> some View {
        modifier(FilePresentations(model: model))
    }
}

private struct FilePresentations: ViewModifier {
    @Bindable var model: FileBrowserModel

    func body(content: Content) -> some View {
        content
            .sheet(item: $model.nameEntry) { entry in
                FileNameSheet(entry: entry, model: model)
            }
            .sheet(item: $model.preview) { preview in
                FilePreviewSheet(model: preview) {
                    // The sheet goes first: Quick Look is shown from the browser once the file is fetched.
                    model.preview = nil
                    model.beginQuickLook(preview.row)
                }
            }
            .confirmationDialog(
                deleteTitle, isPresented: isConfirmingDelete, titleVisibility: .visible, presenting: model.pendingDelete
            ) { target in
                Button(L10n.text("files.delete"), role: .destructive) {
                    Task { await model.confirmDelete(target) }
                }
                .accessibilityIdentifier("files.delete.confirm")
                Button(L10n.text("files.cancel"), role: .cancel) {}
            } message: { target in
                Text(verbatim: Self.deleteMessage(target))
            }
            .alert(
                model.actionFailure?.title ?? "", isPresented: hasFailure, presenting: model.actionFailure
            ) { _ in
                Button(L10n.text("files.ok")) { model.actionFailure = nil }
            } message: { failure in
                Text(verbatim: failure.detail ?? "")
            }
    }

    private var isConfirmingDelete: Binding<Bool> {
        Binding(get: { model.pendingDelete != nil }, set: { if !$0 { model.pendingDelete = nil } })
    }

    private var hasFailure: Binding<Bool> {
        Binding(get: { model.actionFailure != nil }, set: { if !$0 { model.actionFailure = nil } })
    }

    private var deleteTitle: String {
        guard let rows = model.pendingDelete?.rows else { return "" }
        if rows.count == 1, let name = rows.first?.displayName { return L10n.text("files.delete.one \(name)") }
        let count = String(rows.count)
        return L10n.text("files.delete.many \(count)")
    }

    /// A directory takes everything under it along, which needs saying.
    private static func deleteMessage(_ target: PendingFileDelete) -> String {
        target.rows.contains(where: \.isDirectory)
            ? L10n.text("files.delete.message.folder") : L10n.text("files.delete.message")
    }
}

struct FileNameSheet: View {
    @State var entry: FileNameEntry
    let model: FileBrowserModel
    @Environment(\.dismiss) private var dismiss

    private var title: String {
        if case .newFolder = entry.purpose { return L10n.text("files.newFolder") }
        return L10n.text("files.rename")
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField(L10n.text("files.name"), text: $entry.text)
                    .nyaPlainEntry()
                    .accessibilityIdentifier("files.name.field")
                if entry.issue == .invalid {
                    Text(verbatim: L10n.text("files.name.invalid"))
                        .foregroundStyle(Palette.failure)
                        .accessibilityIdentifier("files.name.invalid")
                }
            }
            .nyaForm()
            .navigationTitle(title)
            .nyaDetailTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("files.cancel")) { dismiss() }.accessibilityIdentifier("files.name.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("files.ok")) { Task { await model.commit(entry) } }
                        .disabled(entry.issue != nil)
                        .accessibilityIdentifier("files.name.confirm")
                }
            }
        }
        .nyaSheetSize(width: 420, height: 200)
    }
}

/// A look at a file: text as code, with line numbers and colours, or an image to zoom. What it cannot show goes to Quick Look.
struct FilePreviewSheet: View {
    let model: FilePreviewModel
    let quickLook: () -> Void
    @Environment(\.dismiss) private var dismiss
    /// Long lines wrap on a phone and run on to the side elsewhere, at first.
    @State private var wraps = !PlatformTraits.isMac

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(model.row.displayName)
                .nyaSubtitle(subtitle)
                .nyaDetailTitle()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(L10n.text("files.done")) { dismiss() }
                            .accessibilityIdentifier("files.preview.done")
                            .nyaRecordsFrame("files.preview.done")
                    }
                    ToolbarItem(placement: .primaryAction) { menu }
                }
        }
        .nyaSheetSize(width: 720, height: 560)
        .task { await model.load() }
        .accessibilityIdentifier("files.preview")
    }

    @ViewBuilder private var content: some View {
        switch model.content {
        case .loading:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .text(let text, let isCut):
            CodePreview(text: text, fileName: model.row.name, isCut: isCut, wraps: wraps, line: model.line)
        case .image(let image):
            ZoomableImage(image: image).background(Palette.insetSurface)
        case .tooLarge:
            message(L10n.text("files.preview.tooLarge"), identifier: "files.preview.tooLarge")
        case .notPreviewable:
            message(L10n.text("files.preview.none"), identifier: "files.preview.none")
        case .failed(let failure):
            message(failure.title, identifier: "files.preview.failed")
        }
    }

    /// Wrapping and copying for text, and Quick Look for anything.
    private var menu: some View {
        Menu {
            if case .text(let text, _) = model.content {
                Toggle(isOn: $wraps) {
                    Label {
                        Text(verbatim: L10n.text("files.preview.wrap"))
                    } icon: {
                        Image(systemName: "text.alignleft")
                    }
                }
                .accessibilityIdentifier("files.preview.wrap")
                Button {
                    Clipboard.copy(text)
                } label: {
                    Label { Text(verbatim: L10n.text("files.preview.copy")) } icon: { Image(systemName: "doc.on.doc") }
                }
                .accessibilityIdentifier("files.preview.copy")
            }
            Button(action: quickLook) {
                Label { Text(verbatim: L10n.text("files.quickLook")) } icon: { Image(systemName: "eye") }
            }
            .accessibilityIdentifier("files.preview.quickLook")
        } label: {
            Label { Text(verbatim: L10n.text("files.preview.more")) } icon: { Image(systemName: "ellipsis") }
        }
        .accessibilityIdentifier("files.preview.more")
    }

    /// How big it is, and for text how many lines.
    private var subtitle: String? {
        let size = model.row.size.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) }
        guard case .text(let text, _) = model.content else { return size }
        var count = 0
        text.enumerateLines { _, _ in count += 1 }
        let number = String(count)
        let lines = L10n.text("files.preview.lines \(number)")
        return [lines, size].compactMap { $0 }.joined(separator: " · ")
    }

    private func message(_ text: String, identifier: String) -> some View {
        ContentUnavailableView {
            Label { Text(verbatim: text) } icon: { Image(systemName: "doc.questionmark") }
        } actions: {
            Button(L10n.text("files.quickLook"), action: quickLook)
                .buttonStyle(.bordered)
                .accessibilityIdentifier("files.preview.openQuickLook")
        }
        .accessibilityIdentifier(identifier)
    }
}
