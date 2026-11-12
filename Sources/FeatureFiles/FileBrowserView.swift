import DesignSystem
import Domain
import HostLink
import Navigation
import SwiftUI
import Transfers
import UniformTypeIdentifiers

/// One machine's files, as a panel beside the terminal, or a sheet on a phone. Its controls are in its own header, so that it
/// adds nothing to the window's toolbar.
public struct FileBrowserView: View {
    private let hub: FilesHub
    private let machine: MachineID
    private let machineName: String
    private let startPath: String?
    @Bindable private var model: FileBrowserModel
    @State private var showsUploadPicker = false
    @State private var showsDownloadPicker = false
    @State private var downloadSubject: [FileRow] = []

    /// The browser of `place`, a tab or a machine's page, which keeps its own folder.
    public init(
        hub: FilesHub, place: FilesPlace, machineName: String, startPath: String?
    ) {
        self.hub = hub
        machine = place.machine
        self.machineName = machineName
        self.startPath = startPath
        model = hub.browser(for: place)
    }

    public var body: some View {
        VStack(spacing: 0) {
            // A Mac's panel starts with its path: whose files the window shows already, and what the header's menu had is the
            // list's own menu, a right click on its empty part, as the Finder's.
            if !PlatformTraits.isMac { FilesPanelHeader(title: machineName, model: model, upload: beginUpload) }
            FilePathBar(model: model)
            Divider()
            content
            QuickLookFetchBar(quickLook: model.quickLook)
            // A Mac's table has its menu for what is selected, as the Finder does.
            if !PlatformTraits.isMac, !model.selection.isEmpty { selectionBar }
            TransferListPanel(hub: hub, machine: machine)
        }
        .dropDestination(for: URL.self) { urls, _ in
            Task { await model.upload(urls) }
            return true
        }
        .nyaEditScope()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("files.browser")
        // The first time only: a tab come back to has its browser where it was left, not at its pane's directory again.
        .onAppear { if model.path == nil { model.start(at: startPath) } }
        .onChange(of: startPath) { _, new in model.start(at: new) }
        .filePresentations(model: model)
        // iOS's. A Mac's table drives the panel. Not ended in `onDisappear`: a view can be replaced by a new one of itself, and the
        // old one's disappearing ended the fetch.
        .nyaQuickLook(Binding(get: { model.quickLook.url }, set: { if $0 == nil { model.quickLook.end() } }))
        .fileImporter(
            isPresented: $showsUploadPicker, allowedContentTypes: [.item, .folder], allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result { Task { await model.upload(urls) } }
        }
        .fileImporter(isPresented: $showsDownloadPicker, allowedContentTypes: [.folder]) { result in
            if case .success(let directory) = result { Task { await model.download(downloadSubject, to: directory) } }
        }
    }

    @ViewBuilder private var content: some View {
        if let failure = model.failure {
            FileFailureView(failure: failure) { model.reload() }
        } else if model.path == nil {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity).accessibilityIdentifier("files.loading")
        } else {
            VStack(spacing: 0) {
                if let miss = model.revealMiss { missNotice(miss) }
                if model.isTruncated {
                    InlineNotice(severity: .warning, title: L10n.text("files.truncated"))
                        .padding(Spacing.small)
                        .accessibilityIdentifier("files.truncated")
                }
                rows
                    .accessibilityIdentifier("files.list")
                    .nyaRecordsFrame("files.list")
                    .overlay {
                        if model.rows.isEmpty, !model.isLoading {
                            Text(verbatim: L10n.text("files.empty"))
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("files.empty")
                                // A right click on it is on the list's empty part, whose menu makes a folder here.
                                .allowsHitTesting(false)
                        }
                    }
                    .overlay(alignment: .top) {
                        if model.isLoading {
                            ProgressView().controlSize(.small).padding(Spacing.small).allowsHitTesting(false)
                        }
                    }
            }
        }
    }

    /// A followed path that is not there, and what was looked for, which says where a relative one was taken from.
    private func missNotice(_ miss: FileRevealMiss) -> some View {
        let (asked, lookedFor) = (SafeName.display(miss.asked), SafeName.display(miss.lookedFor))
        return InlineNotice(
            severity: .warning, title: L10n.text("files.reveal.missing \(asked)"),
            message: L10n.text("files.reveal.nearest \(lookedFor)")
        ) {
            Button(L10n.text("files.ok")) { model.revealMiss = nil }
                .controlSize(.small)
                .accessibilityIdentifier("files.reveal.dismiss")
        }
        .padding(Spacing.small)
        .accessibilityIdentifier("files.reveal.missing")
    }

    /// A table on a Mac, as the Finder's list view, which has its own keys and brings a row into view itself. A list on iOS, as the
    /// Files app's, where a tap opens and a swipe acts. A row a followed path selected is brought into view, once the rows that hold
    /// it are laid out.
    @ViewBuilder private var rows: some View {
        if PlatformTraits.isMac {
            FileTable(model: model, download: beginDownload, upload: beginUpload)
        } else {
            ScrollViewReader { proxy in
                list
                    .modifier(FileListKeys(model: model))
                    .onAppear { scroll(to: model.scrollTarget, proxy) }
                    .onChange(of: model.scrollTarget) { _, target in scroll(to: target, proxy) }
            }
        }
    }

    /// After this update, when the rows are there, and once.
    private func scroll(to target: FileScrollTarget?, _ proxy: ScrollViewProxy) {
        guard let target else { return }
        Task { @MainActor in
            // Up and down only: a table wider than the panel would otherwise be moved to its middle, past the names.
            proxy.scrollTo(target.rowID, anchor: .leading)
            if model.scrollTarget == target { model.scrollTarget = nil }
        }
    }

    private var list: some View {
        List(selection: $model.selection) {
            ForEach(model.rows) { row in
                FileRowView(row: row, permissions: model.permissionsText(row)) { model.open(row) }
                    .tag(row.id)
                    .contextMenu { FileRowMenu(rows: [row], model: model, download: beginDownload) }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) { swipeActions(for: row) }
                    .onDrag { FileDragOut.provider(for: row, model: model) }
                    .listRowInsets(EdgeInsets(top: 5, leading: Spacing.large, bottom: 5, trailing: Spacing.large))
            }
        }
        .listStyle(.plain)
        // As dense as the Files app's list: a row is its two short lines, not the system's 44-point minimum and more.
        .environment(\.defaultMinListRowHeight, 36)
    }

    @ViewBuilder private func swipeActions(for row: FileRow) -> some View {
        DestructiveSwipeButton(L10n.text("files.delete"), identifier: "files.swipe.delete") {
            model.requestDelete([row])
        }
        Button(L10n.text("files.rename")) { model.beginRename(row) }
            .accessibilityIdentifier("files.swipe.rename")
        if !row.isDirectory {
            Button(L10n.text("files.quickLook")) { model.beginQuickLook(row) }
                .accessibilityIdentifier("files.swipe.quickLook")
        }
        Button(L10n.text("files.download")) { beginDownload([row]) }
            .accessibilityIdentifier("files.swipe.download")
    }

    /// What can be done to what is picked.
    private var selectionBar: some View {
        HStack(spacing: Spacing.large) {
            Text(verbatim: selectionText).font(Typeface.caption).foregroundStyle(.secondary)
            Spacer()
            Button {
                beginDownload(model.selectedRows)
            } label: {
                Label {
                    Text(verbatim: L10n.text("files.download"))
                } icon: {
                    Image(systemName: "square.and.arrow.down")
                }
            }
            .accessibilityIdentifier("files.download")
            Button(role: .destructive) {
                model.requestDelete(model.selectedRows)
            } label: {
                Label { Text(verbatim: L10n.text("files.delete")) } icon: { Image(systemName: "trash") }
            }
            .accessibilityIdentifier("files.delete")
        }
        .padding(.horizontal, Spacing.medium)
        .padding(.vertical, Spacing.small)
    }

    private var selectionText: String {
        let count = String(model.selection.count)
        return L10n.text("files.selected \(count)")
    }

    private func beginDownload(_ rows: [FileRow]) {
        if let directory = model.dependencies.testDownloadDirectory {
            Task { await model.download(rows, to: directory) }
        } else if PlatformTraits.isMac {
            downloadSubject = rows
            showsDownloadPicker = true
        } else if let directory = model.dependencies.downloads {
            Task { await model.downloadToAppFolder(rows, directory) }
        }
    }

    private func beginUpload() {
        if let file = model.dependencies.testUploadFile {
            Task { await model.upload([file]) }
        } else {
            showsUploadPicker = true
        }
    }
}

/// What stands in for a list that could not be read.
struct FileFailureView: View {
    let failure: FileBrowserFailure
    let retry: () -> Void

    var body: some View {
        VStack(spacing: Spacing.medium) {
            InlineNotice(severity: failure.isHard ? .failure : .warning, title: failure.title,
                message: failure.detail) {
                Button(L10n.text("files.retry"), action: retry).accessibilityIdentifier("files.retry")
            }
            .accessibilityIdentifier("files.failure.\(failure.identifier)")
        }
        .padding(Spacing.large)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

extension FileBrowserFailure {
    var identifier: String {
        switch self {
        case .permissionDenied: "permissionDenied"
        case .gone: "gone"
        case .disconnected: "disconnected"
        case .machineUnavailable: "machineUnavailable"
        case .other: "other"
        }
    }

    /// Trying again by itself would not help.
    var isHard: Bool {
        switch self {
        case .permissionDenied, .machineUnavailable, .other: true
        case .gone, .disconnected: false
        }
    }

    var title: String {
        switch self {
        case .permissionDenied: L10n.text("failure.permissionDenied")
        case .gone: L10n.text("failure.gone")
        case .disconnected: L10n.text("failure.disconnected")
        case .machineUnavailable: L10n.text("failure.machineUnavailable")
        case .other: L10n.text("failure.other")
        }
    }

    var detail: String? {
        switch self {
        case .permissionDenied(let path), .gone(let path): SafeName.display(path)
        case .disconnected(let why), .other(let why), .machineUnavailable(let why): SafeName.display(why)
        }
    }
}
