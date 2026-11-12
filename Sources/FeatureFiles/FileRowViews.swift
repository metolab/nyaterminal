import DesignSystem
import SwiftUI

/// What can be done to one row, or to the rows a Mac's table has selected, in whichever menu shows it.
struct FileRowMenu: View {
    let rows: [FileRow]
    let model: FileBrowserModel
    let download: ([FileRow]) -> Void

    private var single: FileRow? { rows.count == 1 ? rows.first : nil }

    var body: some View {
        if let row = single {
            Button(L10n.text("files.open")) { model.open(row) }
                .accessibilityIdentifier("files.menu.open")
            if !row.isDirectory {
                Button(L10n.text("files.quickLook")) { model.beginQuickLook(row) }
                    .accessibilityIdentifier("files.menu.quickLook")
                Button(L10n.text("files.preview")) { model.beginPreview(row) }
                    .accessibilityIdentifier("files.menu.preview")
            }
            Divider()
        }
        if !rows.isEmpty {
            Button(L10n.text("files.download")) { download(rows) }
                .accessibilityIdentifier("files.menu.download")
        }
        if let row = single {
            Button(L10n.text("files.rename")) { model.beginRename(row) }
                .accessibilityIdentifier("files.menu.rename")
        }
        if !rows.isEmpty {
            Divider()
            Button(L10n.text("files.delete"), role: .destructive) { model.requestDelete(rows) }
                .accessibilityIdentifier("files.menu.delete")
        }
    }
}

/// A row as the Files app has it on iOS: the kind's icon, the name, and below it when and how big. A tap opens it.
struct FileRowView: View {
    let row: FileRow
    let permissions: String
    let open: () -> Void

    private var details: String {
        var parts = [row.modifiedText]
        if !row.isDirectory { parts.append(row.sizeText) }
        return parts.filter { $0 != "--" }.joined(separator: " – ")
    }

    var body: some View {
        HStack(spacing: Spacing.medium + 2) {
            FileIcon(name: row.name, kind: row.iconKind)
                .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: row.displayName).font(.callout).lineLimit(1).truncationMode(.middle)
                if !details.isEmpty {
                    // Caption, not smaller: the audit measured caption 2's grey as too faint, and it stopped growing with the type.
                    Text(verbatim: details).font(Typeface.caption).foregroundStyle(.secondary).lineLimit(1...2)
                }
            }
            Spacer(minLength: 0)
            if row.isDirectory {
                Image(systemName: "chevron.right")
                    .font(Typeface.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: open)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: row.displayName))
        .accessibilityValue(Text(verbatim: [row.kindText, details, permissions].filter { !$0.isEmpty }
            .joined(separator: ", ")))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, open)
        .accessibilityIdentifier("files.row.\(row.displayName)")
    }
}

/// The keys of a focused file list on iOS, with a keyboard: Return opens, Space looks and Space again stops looking, Escape stops a
/// look or its fetch, and moving the selection while looking looks at the next one. A Mac's table has the Finder's (`FileTable`).
struct FileListKeys: ViewModifier {
    let model: FileBrowserModel

    func body(content: Content) -> some View {
        content
            .onKeyPress(.return) {
                model.openSelection()
                return .handled
            }
            .onKeyPress(.space) {
                model.toggleQuickLook()
                return .handled
            }
            .onKeyPress(.escape) {
                guard model.quickLook.state != nil else { return .ignored }
                model.quickLook.end()
                return .handled
            }
            .onChange(of: model.selection) { model.quickLookFollowsSelection() }
    }
}
