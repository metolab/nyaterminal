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
            #if !os(macOS)
            iOSHeaderBar
            #endif

            FilePathBar(
                model: model,
                onUpload: { showUploadPicker = true },
                onGoToPath: { openGoToPath() }
            )

            if showGoToPathBar {
                goToPathStrip
            }

            if model.showFilterBar {
                inlineFilterStrip
            }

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
    private var iOSHeaderBar: some View {
        HStack(spacing: 8) {
            Label("Files", systemImage: "folder")
                .font(.headline)
            Spacer()
            Button {
                model.showFilterBar.toggle()
            } label: {
                Image(systemName: "magnifyingglass")
            }
            Menu {
                Button { showUploadPicker = true } label: {
                    Label("Upload…", systemImage: "square.and.arrow.up")
                }
                if model.canPasteFromClipboard() {
                    Button { model.pasteFromClipboard() } label: {
                        Label("Paste Image", systemImage: "doc.on.clipboard")
                    }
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
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 6)
    }

    private var iOSFileList: some View {
        List(model.rows) { row in
            Button {
                model.open(row)
            } label: {
                HStack(spacing: 10) {
                    FileIcon(name: row.name, kind: row.iconKind)
                        .frame(width: 24, height: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.name)
                            .font(.body)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(row.isDirectory ? row.kindText : "\(row.sizeText) · \(row.kindText)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                }
            }
            .buttonStyle(.plain)
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button("Copy Path") { model.copyPaths([row]) }
                    .tint(.indigo)
                if !row.isDirectory {
                    Button("Preview") { model.preview(row) }
                        .tint(.blue)
                }
            }
        }
        .listStyle(.plain)
        .environment(\.defaultMinListRowHeight, 38)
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
    private func downloadWithPanel(_ rows: [FileRowItem]) {
        guard !rows.isEmpty else { return }

        if rows.count == 1, let single = rows.first, !single.isDirectory {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = single.name
            panel.begin { resp in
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
            panel.begin { resp in
                guard resp == .OK, let dir = panel.url else { return }
                model.download(rows: rows, to: dir)
            }
        }
    }
    #endif
}
