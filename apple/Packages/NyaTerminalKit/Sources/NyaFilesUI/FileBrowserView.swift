import NyaCore
import SwiftUI
import UniformTypeIdentifiers

#if canImport(AppKit)
import AppKit
#endif

/// Refactored, high-performance, Quick-Look-free File Browser view.
///
/// Key architecture improvements:
/// - Accepts a persistent `FileBrowserModel` (reused across tab/window switches & panel toggles — zero `NSTableView` rebuilds!).
/// - Keeps `FileTable` permanently mounted (overlaying a lightweight spinner on cold loads instead of tearing down AppKit views).
/// - Integrates inline directory filter (`⌘F`), Go-to-Path bar (`⇧⌘G`), transient toast feedback,
///   shortcut Copy/Paste (`⌘C`/`⌘V`/`⌥⌘C`), drag-in/out, and our Unified Floating Preview!
public struct FileBrowserView: View {
    @Bindable var model: FileBrowserModel
    private let onTogglePreviewSpace: () -> Void
    private let onClosePanel: (() -> Void)?

    @State private var showUploadPicker: Bool = false
    @State private var showGoToPathBar: Bool = false
    @State private var goToPathInput: String = ""
    #if !os(macOS)
    @State private var shareFileURL: URL?
    @State private var isSelectingIOS: Bool = false
    #endif
    @FocusState private var filterFocused: Bool
    @FocusState private var goToPathFocused: Bool

    public init(
        model: FileBrowserModel,
        onTogglePreviewSpace: @escaping () -> Void = {},
        onClosePanel: (() -> Void)? = nil
    ) {
        self.model = model
        self.onTogglePreviewSpace = onTogglePreviewSpace
        self.onClosePanel = onClosePanel
    }

    public var body: some View {
        VStack(spacing: 0) {
            FilePathBar(
                model: model,
                onUpload: { showUploadPicker = true },
                onGoToPath: { openGoToPath() }
            )

            if showGoToPathBar {
                goToPathStrip
            }

            #if os(macOS)
            if model.showFilterBar {
                inlineFilterStrip
            }
            #endif

            if !model.exists {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                    Text("Not found — showing \(model.resolvedPath)")
                        .font(.caption2)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(.orange.opacity(0.12))
            }

            if model.isTruncated {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.circle")
                    Text("Large folder truncated to first \(model.rawEntries.count) items")
                        .font(.caption2)
                        .lineLimit(1)
                    Spacer()
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(.blue.opacity(0.10))
            }

            if let err = model.errorMessage {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                    Spacer()
                    Button("Retry") { model.refresh() }
                        .font(.caption2)
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    Button {
                        model.errorMessage = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                    }
                    .buttonStyle(.borderless)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }

            ZStack(alignment: .bottom) {
                contentList

                if model.loading && model.rows.isEmpty {
                    ProgressView()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .allowsHitTesting(false)
                } else if !model.loading && model.rows.isEmpty {
                    emptyFolderOverlay
                        .allowsHitTesting(false)
                }

                if let toast = model.toastMessage {
                    toastPill(toast)
                        .padding(.bottom, 10)
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            footerStatusBar

            if !model.transfers.items.isEmpty {
                Divider()
                transferSection
            }
        }
        .fileImporter(
            isPresented: $showUploadPicker,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result {
                model.upload(localURLs: urls)
            }
        }
        .onChange(of: model.showFilterBar) { _, shown in
            if shown {
                filterFocused = true
            }
        }
        #if !os(macOS)
        .searchable(
            text: $model.filterQuery,
            placement: .navigationBarDrawer(displayMode: .automatic),
            prompt: "Filter files in folder"
        )
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if isSelectingIOS {
                    Button("Done") {
                        isSelectingIOS = false
                        model.selection.removeAll()
                    }
                } else {
                    Button {
                        showUploadPicker = true
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel("Upload Files")

                    Menu {
                        Button {
                            isSelectingIOS = true
                        } label: {
                            Label("Select Multiple", systemImage: "checkmark.circle")
                        }
                        Button {
                            showUploadPicker = true
                        } label: {
                            Label("Upload Files…", systemImage: "square.and.arrow.up")
                        }
                        if model.canPasteFromClipboard() {
                            Button {
                                model.pasteFromClipboard()
                            } label: {
                                Label(model.pasteClipboardActionTitle(), systemImage: "doc.on.clipboard")
                            }
                        }
                        Button {
                            openGoToPath()
                        } label: {
                            Label("Go to Path…", systemImage: "folder.badge.questionmark")
                        }
                        Button {
                            model.clipboardService.copyText(model.resolvedPath)
                            model.showToast("Copied folder path")
                        } label: {
                            Label("Copy Current Path", systemImage: "link")
                        }
                        Button {
                            model.refresh()
                        } label: {
                            Label("Refresh", systemImage: "arrow.clockwise")
                        }
                        Divider()
                        Picker("Sort By", selection: $model.sort.key) {
                            Text("Name").tag(FileSortKey.name)
                            Text("Date Modified").tag(FileSortKey.modified)
                            Text("Size").tag(FileSortKey.size)
                        }
                        Toggle("Ascending", isOn: $model.sort.ascending)
                        Toggle("Show Hidden Files", isOn: $model.showHidden)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("File Browser Options")
                }
            }
        }
        .sheet(isPresented: Binding(
            get: { shareFileURL != nil },
            set: { if !$0 { shareFileURL = nil } }
        )) {
            if let url = shareFileURL {
                IOSShareActivitySheet(url: url)
                    .presentationDetents([.medium, .large])
            }
        }
        #endif
    }

    // MARK: - Inline Bars & Overlays

    private var inlineFilterStrip: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.caption2)
                .foregroundStyle(.secondary)
            TextField("Filter files in folder…", text: $model.filterQuery)
                .textFieldStyle(.plain)
                .font(.caption)
                .focused($filterFocused)
                #if os(macOS)
                .onExitCommand {
                    model.showFilterBar = false
                    model.filterQuery = ""
                    model.requestTableFocus()
                }
                #endif
            if !model.filterQuery.isEmpty {
                Button {
                    model.filterQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            Button("Done") {
                model.showFilterBar = false
                model.filterQuery = ""
                model.requestTableFocus()
            }
            .font(.caption2)
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
        .padding(.horizontal, 8)
        .padding(.bottom, 4)
    }

    private var goToPathStrip: some View {
        HStack(spacing: 6) {
            Image(systemName: "folder.badge.questionmark")
                .font(.caption2)
                .foregroundStyle(.secondary)
            TextField("Go to path (e.g. /var/log or ~/Code)…", text: $goToPathInput)
                .textFieldStyle(.plain)
                .font(.caption.monospaced())
                .focused($goToPathFocused)
                .onSubmit {
                    model.goToPath(goToPathInput)
                    showGoToPathBar = false
                    model.requestTableFocus()
                }
                #if os(macOS)
                .onExitCommand {
                    showGoToPathBar = false
                    model.requestTableFocus()
                }
                #endif
            Button("Go") {
                model.goToPath(goToPathInput)
                showGoToPathBar = false
                model.requestTableFocus()
            }
            .font(.caption2)
            .buttonStyle(.bordered)
            .controlSize(.mini)
            Button {
                showGoToPathBar = false
                model.requestTableFocus()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.accentColor.opacity(0.10))
        )
        .padding(.horizontal, 8)
        .padding(.bottom, 4)
    }

    private func openGoToPath() {
        goToPathInput = model.resolvedPath
        showGoToPathBar = true
        goToPathFocused = true
    }

    private var emptyFolderOverlay: some View {
        VStack(spacing: 6) {
            Image(systemName: model.filterQuery.isEmpty ? "folder" : "magnifyingglass")
                .font(.title3)
                .foregroundStyle(.tertiary)
            Text(model.filterQuery.isEmpty ? "Empty Folder" : "No matches for \"\(model.filterQuery)\"")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func toastPill(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.circle.fill")
                .font(.caption2)
                .foregroundStyle(.green)
            Text(message)
                .font(.caption2.weight(.medium))
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.separator.opacity(0.4), lineWidth: 0.5))
    }

    private var footerStatusBar: some View {
        HStack(spacing: 8) {
            if model.busyMessage != nil {
                ProgressView()
                    .controlSize(.mini)
            }
            Text(model.statusSummary)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            #if os(macOS)
            if model.loading && !model.rows.isEmpty {
                ProgressView()
                    .controlSize(.mini)
            }
            #endif
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .overlay(alignment: .top) {
            Rectangle().fill(Color.primary.opacity(0.06)).frame(height: 1)
        }
    }

    // MARK: - Content List

    @ViewBuilder
    private var contentList: some View {
        #if canImport(AppKit)
        FileTable(
            model: model,
            onDownload: { rows in downloadWithPanel(rows) },
            onUpload: { showUploadPicker = true },
            onGoToPath: { openGoToPath() },
            onTogglePreviewSpace: onTogglePreviewSpace
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #else
        iOSFileList
        #endif
    }

    #if !os(macOS)
    private var iOSFileList: some View {
        VStack(spacing: 0) {
            List(model.rows) { row in
                let isSelected = model.selection.contains(row.id)
                Button {
                    if isSelectingIOS {
                        if isSelected {
                            model.selection.remove(row.id)
                        } else {
                            model.selection.insert(row.id)
                        }
                    } else {
                        model.open(row)
                    }
                } label: {
                    HStack(spacing: 12) {
                        if isSelectingIOS {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                                .font(.title3)
                        }
                        FileIcon(name: row.name, kind: row.iconKind)
                            .frame(width: 26, height: 26)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.name)
                                .font(.body)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(iOSRowSubtitle(row))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 6)
                        if !isSelectingIOS && row.isDirectory {
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    if !isSelectingIOS {
                        Button {
                            model.onInsertPathsInTerminal?([row.path])
                        } label: {
                            Label("Insert", systemImage: "terminal")
                        }
                        .tint(.green)
                    }
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    if !isSelectingIOS {
                        Button {
                            model.copyPaths([row])
                        } label: {
                            Label("Copy Path", systemImage: "link")
                        }
                        .tint(.indigo)
                        if !row.isDirectory {
                            Button {
                                model.preview(row)
                            } label: {
                                Label("Preview", systemImage: "eye")
                            }
                            .tint(.blue)
                        }
                    }
                }
                .contextMenu {
                    if row.isDirectory {
                        Button {
                            model.open(row)
                        } label: {
                            Label("Open Folder", systemImage: "folder")
                        }
                    } else {
                        Button {
                            model.preview(row)
                        } label: {
                            Label("Preview", systemImage: "eye")
                        }
                        Button {
                            shareRowIOS(row)
                        } label: {
                            Label("Share / Save…", systemImage: "square.and.arrow.up")
                        }
                    }
                    Button {
                        model.onInsertPathsInTerminal?([row.path])
                    } label: {
                        Label("Insert Path in Terminal", systemImage: "terminal")
                    }
                    Button {
                        model.copyPaths([row])
                    } label: {
                        Label("Copy Path", systemImage: "link")
                    }
                }
            }
            .listStyle(.plain)
            .refreshable {
                await model.refreshAndWait()
            }
            .environment(\.defaultMinListRowHeight, 48)

            if isSelectingIOS && !model.selection.isEmpty {
                Divider()
                HStack(spacing: 16) {
                    Button {
                        model.copySelectedPaths()
                        isSelectingIOS = false
                        model.selection.removeAll()
                    } label: {
                        Label("Copy Paths", systemImage: "link")
                    }
                    Spacer()
                    if model.onInsertPathsInTerminal != nil {
                        Button {
                            model.insertPathsInTerminal(model.selectedRows)
                            isSelectingIOS = false
                            model.selection.removeAll()
                        } label: {
                            Label("Insert in Terminal", systemImage: "terminal")
                        }
                    }
                }
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.bar)
            }
        }
    }

    private func iOSRowSubtitle(_ row: FileRowItem) -> String {
        if row.isDirectory {
            return row.modifiedText.isEmpty ? row.kindText : "\(row.kindText) · \(row.modifiedText)"
        }
        if row.modifiedText.isEmpty {
            return "\(row.sizeText) · \(row.kindText)"
        }
        return "\(row.sizeText) · \(row.modifiedText)"
    }

    private func shareRowIOS(_ row: FileRowItem) {
        let ref = row.transferRef(nodeId: model.nodeId)
        model.busyMessage = "Preparing \(row.name)…"
        Task { @MainActor in
            defer { model.busyMessage = nil }
            do {
                let localURL = try await model.materializer.materialize(ref, trackTransfer: false)
                shareFileURL = localURL
            } catch {
                model.errorMessage = "Share failed: \(error.localizedDescription)"
            }
        }
    }
    #endif

    private var transferSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Transfers")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Clear") { model.transfers.clearFinished() }
                    .font(.caption2)
                    .buttonStyle(.borderless)
            }
            ForEach(model.transfers.items.prefix(4)) { item in
                HStack(spacing: 6) {
                    Image(systemName: item.direction == .upload ? "arrow.up.circle" : "arrow.down.circle")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(item.fileName)
                        .font(.caption2)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    switch item.state {
                    case .running:
                        ProgressView().controlSize(.mini)
                    case .completed(let bytes):
                        Text(FileMetadataFormatter.formatSize(bytes, isDirectory: false))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    case .failed(let msg):
                        Text(msg)
                            .font(.caption2)
                            .foregroundStyle(.red)
                            .lineLimit(1)
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    #if canImport(AppKit)
    private func presentBrowserPanel(
        _ panel: NSSavePanel,
        completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void
    ) {
        if let host = NSApp.mainWindow ?? NSApp.keyWindow, host.attachedSheet == nil {
            panel.beginSheetModal(for: host) { resp in
                Task { @MainActor in completion(resp) }
            }
        } else {
            panel.level = NSWindow.Level(
                rawValue: max(NSWindow.Level.modalPanel.rawValue, NSWindow.Level.floating.rawValue + 1)
            )
            panel.begin { resp in
                Task { @MainActor in completion(resp) }
            }
        }
    }

    private func downloadWithPanel(_ rows: [FileRowItem]) {
        guard !rows.isEmpty else { return }

        if rows.count == 1, let single = rows.first, !single.isDirectory {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = single.name
            presentBrowserPanel(panel) { resp in
                guard resp == .OK, let dest = panel.url else { return }
                let nid = model.nodeId
                let backend = model.backend
                Task { @MainActor in
                    do {
                        _ = try await backend.downloadFile(
                            nodeId: nid,
                            remotePath: single.path,
                            localPath: dest.path,
                            trackTransfer: true
                        )
                        model.showToast("Saved \(dest.lastPathComponent)")
                    } catch {
                        model.errorMessage = "Download failed: \(error.localizedDescription)"
                    }
                }
            }
        } else {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = "Download Here"
            presentBrowserPanel(panel) { resp in
                guard resp == .OK, let dir = panel.url else { return }
                model.download(rows: rows, to: dir)
            }
        }
    }
    #endif
}
