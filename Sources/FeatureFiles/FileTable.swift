import DesignSystem
import Foundation
import SwiftUI

/// A Mac's files, as the Finder's list view has them: a table, a click selects, a double click or Return opens, Space looks, and the
/// columns sort by their header and hide from its menu. Permissions are there too, hidden until asked for.
struct FileTable: View {
    @Bindable var model: FileBrowserModel
    let download: ([FileRow]) -> Void
    @State private var columns = TableColumnCustomization<FileRow>()

    var body: some View {
        Table(of: FileRow.self, selection: $model.selection, sortOrder: sortOrder, columnCustomization: $columns) {
            TableColumn(L10n.text("files.column.name"), value: \.name) { row in
                HStack(spacing: Spacing.small + 2) {
                    FileIcon(name: row.name, kind: row.iconKind).frame(width: 16, height: 16)
                    Text(verbatim: row.displayName).lineLimit(1).truncationMode(.middle)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: row.displayName))
                .accessibilityIdentifier("files.row.\(row.displayName)")
                .nyaRecordsFrame("files.row.\(row.displayName)")
            }
            .width(min: 120, ideal: 220)
            .customizationID("name")
            .disabledCustomizationBehavior(.visibility)
            TableColumn(L10n.text("files.column.modified"), value: \.sortDate) { row in
                Text(verbatim: row.modifiedText).foregroundStyle(.secondary).lineLimit(1)
            }
            .width(min: 80, ideal: 130)
            .customizationID("modified")
            TableColumn(L10n.text("files.column.size"), value: \.sortSize) { row in
                Text(verbatim: row.sizeText).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 50, ideal: 64)
            .customizationID("size")
            TableColumn(L10n.text("files.column.kind")) { row in
                Text(verbatim: row.kindText).foregroundStyle(.secondary).lineLimit(1)
            }
            .width(min: 60, ideal: 110)
            .customizationID("kind")
            .defaultVisibility(.hidden)
            TableColumn(L10n.text("files.column.permissions")) { row in
                Text(verbatim: model.permissionsText(row)).font(Typeface.code).foregroundStyle(.secondary)
            }
            .width(min: 80, ideal: 90)
            .customizationID("permissions")
            .defaultVisibility(.hidden)
        } rows: {
            ForEach(model.rows) { row in
                TableRow(row).itemProvider { FileDragOut.provider(for: row, model: model) }
            }
        }
        .nyaAlternatingRows()
        .contextMenu(forSelectionType: String.self) { ids in
            FileRowMenu(rows: rows(ids), model: model, download: download)
        } primaryAction: { ids in
            if let row = rows(ids).first, ids.count == 1 { model.open(row) }
        }
    }

    private func rows(_ ids: Set<String>) -> [FileRow] {
        model.rows.filter { ids.contains($0.id) }
    }

    /// The model's one key, as the table's header shows and changes it.
    private var sortOrder: Binding<[KeyPathComparator<FileRow>]> {
        Binding(
            get: {
                let order: SortOrder = model.sort.ascending ? .forward : .reverse
                switch model.sort.key {
                case .name: return [KeyPathComparator(\FileRow.name, order: order)]
                case .size: return [KeyPathComparator(\FileRow.sortSize, order: order)]
                case .modified: return [KeyPathComparator(\FileRow.sortDate, order: order)]
                }
            },
            set: { comparators in
                guard let first = comparators.first else { return }
                let path = first.keyPath
                let key: FileSortKey = if path == \FileRow.sortSize as PartialKeyPath<FileRow> {
                    .size
                } else if path == \FileRow.sortDate as PartialKeyPath<FileRow> {
                    .modified
                } else {
                    .name
                }
                model.sort = FileSort(key: key, ascending: first.order == .forward)
            }
        )
    }
}

/// What every way of showing a row says about it.
extension FileRow {
    var iconKind: FileIconKind {
        switch type {
        case .directory: .folder
        case .symlink: .link
        case .file: .file
        case .other: .other
        }
    }

    var sortSize: UInt64 { isDirectory ? 0 : size ?? 0 }
    var sortDate: Date { modified ?? .distantPast }

    var sizeText: String {
        guard !isDirectory, let size else { return "--" }
        return ByteCountFormatter.string(fromByteCount: Int64(clamping: size), countStyle: .file)
    }

    var modifiedText: String {
        modified?.formatted(date: .abbreviated, time: .shortened) ?? "--"
    }

    var kindText: String { FileTypes.kindText(of: name, kind: iconKind) }
}
