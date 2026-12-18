import NyaCore
import SwiftUI
import UniformTypeIdentifiers

#if canImport(AppKit)
import AppKit
#else
import QuickLook
#endif

/// Native Files browser matching legacy NyaTerminal (`6c420ee`):
/// - On macOS: Finder-style `FilePathBar` at the top (no extra header bar!) + real AppKit `NSTableView`
///   with Finder icons, sortable/toggleable columns, `Space` Quick Look (`QLPreviewPanel`), type-to-select,
///   drag-in upload, drag-out `NSFilePromiseProvider`, and native `NSMenu` context menus.
/// - On iOS: Native `List` with Files-style icons, swipe actions, and system `.quickLookPreview`.
public struct FileBrowserView: View {
    @State private var model: FileBrowserModel
    private let initialPath: String
    private let highlightLine: Int?
    private let onClosePanel: (() -> Void)?

    @State private var showUploadPicker: Bool = false

    public init(
        store: FleetStore,
        nodeId: String,
        initialPath: String = "~",
        highlightLine: Int? = nil,
        onClosePanel: (() -> Void)? = nil
    ) {
        self._model = State(initialValue: FileBrowserModel(store: store, nodeId: nodeId, initialPath: initialPath))
        self.initialPath = initialPath
        self.highlightLine = highlightLine
        self.onClosePanel = onClosePanel
    }

    public var body: some View {
        VStack(spacing: 0) {
            #if !os(macOS)
            iOSHeaderBar
            #endif

            FilePathBar(model: model, onUpload: { showUploadPicker = true })

            QuickLookFetchBar(quickLook: model.quickLook)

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
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                    Spacer()
                    Button("Retry") { model.refresh() }
                        .font(.caption2)
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }

            contentList

            if !model.store.transfers.items.isEmpty {
                Divider()
                transferSection
            }
        }
        .onAppear {
            model.load(path: initialPath)
            if highlightLine != nil {
                model.openCodePreview(path: initialPath, line: highlightLine)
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
        .sheet(item: $model.codePreview) { doc in
            CodePreviewSheet(doc: doc) {
                model.codePreview = nil
            }
        }
        #if !os(macOS)
        .quickLookPreview(Binding(
            get: { model.quickLook.iosPreviewURL },
            set: { next in if next == nil { model.quickLook.end() } }
        ))
        #endif
    }

    @ViewBuilder
    private var contentList: some View {
        if model.loading && model.rawEntries.isEmpty {
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            #if canImport(AppKit)
            FileTable(
                model: model,
                onDownload: { rows in downloadWithPanel(rows) },
                onUpload: { showUploadPicker = true }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            #else
            iOSFileList
            #endif
        }
    }

    #if !os(macOS)
    private var iOSHeaderBar: some View {
        HStack(spacing: 8) {
            Label("Files", systemImage: "folder")
                .font(.headline)
            Spacer()
            Menu {
                Button { showUploadPicker = true } label: {
                    Label("Upload…", systemImage: "square.and.arrow.up")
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
                if !row.isDirectory {
                    Button("Quick Look") { model.beginQuickLook(row, foldersToo: false) }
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
                Button("Clear") { model.store.transfers.clearFinished() }
                    .font(.caption2)
                    .buttonStyle(.borderless)
            }
            ForEach(model.store.transfers.items.prefix(4)) { item in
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
                        Text(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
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
        let files = rows.filter { !$0.isDirectory }
        guard !files.isEmpty else { return }

        if files.count == 1, let single = files.first {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = single.name
            panel.begin { resp in
                guard resp == .OK, let dest = panel.url else { return }
                Task {
                    do {
                        _ = try await model.store.downloadFile(
                            nodeId: model.nodeId,
                            remotePath: single.path,
                            localPath: dest.path
                        )
                    } catch {
                        await MainActor.run {
                            model.errorMessage = "Download failed: \(error.localizedDescription)"
                        }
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
                model.download(rows: files, to: dir)
            }
        }
    }
    #endif
}

// MARK: - Quick Look Fetch Bar

private struct QuickLookFetchBar: View {
    let quickLook: FileQuickLookController

    var body: some View {
        switch quickLook.state {
        case .fetching(let name):
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Loading \(name) for Quick Look…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                Button("Cancel") { quickLook.end() }
                    .font(.caption)
                    .buttonStyle(.borderless)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
        case .failed(let why):
            HStack(spacing: 8) {
                Text(why)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                Spacer(minLength: 0)
                Button("OK") { quickLook.end() }
                    .font(.caption)
                    .buttonStyle(.borderless)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
        default:
            EmptyView()
        }
    }
}

// MARK: - Direct Single-Sheet Jump Target (`file:line` Clicks from Terminal)

/// Opens a file directly in `CodePreviewSheet` (or falls back to `FileBrowserView` for directories)
/// so clicking a `file:line` link in the terminal shows ONE clean sheet instead of nested sheets.
public struct FileJumpSheetView: View {
    let store: FleetStore
    let request: FileJumpRequest
    let onClose: () -> Void

    @State private var loading: Bool = true
    @State private var doc: CodePreviewDocument?
    @State private var fallbackDir: String?
    @State private var errorMessage: String?

    public init(store: FleetStore, request: FileJumpRequest, onClose: @escaping () -> Void) {
        self.store = store
        self.request = request
        self.onClose = onClose
    }

    public var body: some View {
        Group {
            if let doc {
                CodePreviewSheet(doc: doc, onClose: onClose)
            } else if let dir = fallbackDir {
                NavigationStack {
                    FileBrowserView(store: store, nodeId: request.nodeId, initialPath: dir)
                        .navigationTitle("Files")
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done", action: onClose)
                                    .keyboardShortcut(.cancelAction)
                            }
                        }
                }
                #if os(macOS)
                .frame(minWidth: 640, minHeight: 480)
                #endif
            } else {
                NavigationStack {
                    VStack(spacing: 12) {
                        if loading {
                            ProgressView("Loading \(URL(fileURLWithPath: request.path).lastPathComponent)…")
                        } else if let err = errorMessage {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.title2)
                                .foregroundStyle(.orange)
                            Text(err)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .navigationTitle(URL(fileURLWithPath: request.path).lastPathComponent)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done", action: onClose)
                                .keyboardShortcut(.cancelAction)
                        }
                    }
                }
                #if os(macOS)
                .frame(minWidth: 560, minHeight: 380)
                #endif
            }
        }
        .task(id: request.id) {
            loading = true
            doc = nil
            fallbackDir = nil
            errorMessage = nil

            // Try reading as file when a line number was given or path looks like a file;
            // if read fails (e.g. directory), fall back cleanly to FileBrowserView!
            do {
                let res = try await store.readFileRange(nodeId: request.nodeId, path: request.path)
                let text = String(data: res.data, encoding: .utf8) ?? "<binary file (\(res.totalSize) bytes)>"
                let lines = text.components(separatedBy: .newlines)
                let ext = URL(fileURLWithPath: res.path).pathExtension
                doc = CodePreviewDocument(
                    path: res.path,
                    ext: ext,
                    lines: lines,
                    totalSize: res.totalSize,
                    truncated: !res.eof,
                    highlightLine: request.line
                )
                loading = false
            } catch {
                // If path is a directory (or unreadable as a file), check listDir before giving up
                if request.line == nil,
                   let dirRes = try? await store.listDir(nodeId: request.nodeId, path: request.path),
                   dirRes.exists {
                    fallbackDir = dirRes.resolvedPath
                    loading = false
                } else {
                    errorMessage = error.localizedDescription
                    loading = false
                }
            }
        }
    }
}

// MARK: - Code Preview Sheet (Terminal file:line Jump & Double-Click Preview)

public struct CodePreviewSheet: View {
    let doc: CodePreviewDocument
    let onClose: () -> Void
    @State private var copiedPath = false

    public init(doc: CodePreviewDocument, onClose: @escaping () -> Void) {
        self.doc = doc
        self.onClose = onClose
    }

    public var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(doc.lines.enumerated()), id: \.offset) { idx, line in
                            let lineNumber = idx + 1
                            HStack(alignment: .top, spacing: 10) {
                                Text("\(lineNumber)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 44, alignment: .trailing)
                                Text(SyntaxHighlighter.highlight(line: line, fileExtension: doc.ext))
                                    .font(.caption.monospaced())
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 1)
                            .background(
                                doc.highlightLine == lineNumber
                                    ? Color.accentColor.opacity(0.22)
                                    : Color.clear
                            )
                            .id(lineNumber)
                        }
                    }
                    .textSelection(.enabled)
                    .padding(.vertical, 8)
                }
                .onAppear {
                    if let target = doc.highlightLine {
                        proxy.scrollTo(target, anchor: .center)
                    }
                }
            }
            .navigationTitle(URL(fileURLWithPath: doc.path).lastPathComponent)
            #if os(macOS)
            .navigationSubtitle(doc.path)
            #endif
            .toolbar {
                ToolbarItemGroup(placement: .automatic) {
                    if doc.truncated {
                        Text("Truncated (256 KB)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Button(copiedPath ? "Copied" : "Copy Path") {
                        #if canImport(AppKit)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(doc.path, forType: .string)
                        #else
                        UIPasteboard.general.string = doc.path
                        #endif
                        copiedPath = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            copiedPath = false
                        }
                    }
                    Button("Copy All") {
                        let content = doc.lines.joined(separator: "\n")
                        #if canImport(AppKit)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(content, forType: .string)
                        #else
                        UIPasteboard.general.string = content
                        #endif
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onClose)
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 680, minHeight: 500)
        #endif
    }
}
