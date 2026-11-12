import DesignSystem
import Foundation
import SwiftUI
#if canImport(AppKit)
import AppKit
#endif

/// A Mac's files, as the Finder's list view has them, in AppKit's own table (`FileTableView`): a click selects and keeps the
/// keyboard, Space looks and the arrows move the look, Return renames in place, ⌘↓ or a double click opens, ⌘↑ goes up, ⌘⌫ deletes,
/// typing a name selects it, the header sorts and hides columns, rows drag out to the Finder, and a right click on the list's empty
/// part makes a folder, uploads, sorts and shows hidden files. Nothing on iOS, whose list is a
/// SwiftUI `List` in `FileBrowserView`.
struct FileTable: View {
    let model: FileBrowserModel
    let download: ([FileRow]) -> Void
    let upload: () -> Void
    @Environment(\.nyaFrameRecorder) private var recorder

    var body: some View {
        #if canImport(AppKit)
        FileTableHost(
            state: FileTableState(model), model: model, download: download, upload: upload, recorder: recorder
        )
            // However the selection moved, by the list or by the browser, a look up moves with it.
            .onChange(of: model.selection) { model.quickLookFollowsSelection(foldersToo: true) }
        #else
        EmptyView()
        #endif
    }
}

#if canImport(AppKit)
private struct FileTableHost: NSViewRepresentable {
    let state: FileTableState
    let model: FileBrowserModel
    let download: ([FileRow]) -> Void
    let upload: () -> Void
    let recorder: FrameRecorder?

    func makeCoordinator() -> FileTableController {
        model.lists += 1
        return FileTableController(model: model)
    }

    func makeNSView(context: Context) -> NSScrollView {
        context.coordinator.scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        let controller = context.coordinator
        controller.download = download
        controller.upload = upload
        controller.recorder = recorder
        // What a scripted run measures the table's columns against: the part of it that can be seen.
        recorder?.register("files.table.visible", controller.scroll.contentView)
        controller.apply(state)
    }

    /// The look ends with the last list that shows it. Not at once: a view can be replaced by a new one of itself, and the old one
    /// going ended the fetch that the new one was to show.
    static func dismantleNSView(_ view: NSScrollView, coordinator: FileTableController) {
        coordinator.look.show(nil)
        let model = coordinator.model
        model.lists -= 1
        Task { @MainActor in
            if model.lists == 0 { model.quickLook.end() }
        }
    }
}
#endif

/// What a Mac's file list answers along the responder chain.
public enum FileListActions {
    /// Deletes what is selected, after asking: the menu bar's ⌘⌫ while the list has the keyboard (`FileTableView`).
    public static let deleteSelectedFiles = Selector(("nyaDeleteSelectedFiles:"))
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

    var sizeText: String {
        guard !isDirectory, let size else { return "--" }
        return ByteCountFormatter.string(fromByteCount: Int64(clamping: size), countStyle: .file)
    }

    var modifiedText: String {
        modified?.formatted(date: .abbreviated, time: .shortened) ?? "--"
    }

    var kindText: String { FileTypes.kindText(of: name, kind: iconKind) }
}
