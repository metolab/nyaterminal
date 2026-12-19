import NyaCore
import SwiftUI

#if canImport(AppKit)
import AppKit
#endif

/// The single, unified, non-fragmented Built-in Preview UI rendered inside our macOS floating popup
/// panel and iOS preview sheet. Seamlessly switches across Image, Code/Text, Markdown (Rendered ↔ Source),
/// Video, Audio, PDF, and Binary/Folder Inspector without ever tearing down the window chrome.
public struct UnifiedPreviewView: View {
    @Bindable var session: PreviewSession
    let onClose: () -> Void
    let onTogglePin: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme

    public init(
        session: PreviewSession,
        onClose: @escaping () -> Void,
        onTogglePin: (() -> Void)? = nil
    ) {
        self.session = session
        self.onClose = onClose
        self.onTogglePin = onTogglePin
    }

    private var surfaceBackground: Color {
        colorScheme == .dark
            ? Color(red: 0x1C / 255.0, green: 0x1E / 255.0, blue: 0x22 / 255.0)
            : Color(red: 0xFB / 255.0, green: 0xFB / 255.0, blue: 0xFA / 255.0)
    }

    private var barBackground: Color {
        colorScheme == .dark
            ? Color(red: 0x22 / 255.0, green: 0x25 / 255.0, blue: 0x2B / 255.0)
            : Color(red: 0xF3 / 255.0, green: 0xF3 / 255.0, blue: 0xF1 / 255.0)
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().opacity(0.55)

            ZStack(alignment: .trailing) {
                contentStage
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(surfaceBackground)

                if session.isInfoVisible, let item = session.currentItem {
                    infoInspectorHUD(for: item)
                        .padding(12)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }

                if let toast = session.toastMessage {
                    VStack {
                        Spacer()
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                            Text(toast)
                                .font(.caption.weight(.medium))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(.separator.opacity(0.45), lineWidth: 0.5))
                        .padding(.bottom, 58)
                    }
                    .frame(maxWidth: .infinity)
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider().opacity(0.55)
            footerBar
        }
        .background(surfaceBackground)
        #if os(macOS)
        .ignoresSafeArea(.container, edges: .top)
        #endif
        .animation(.easeOut(duration: 0.16), value: session.isInfoVisible)
        .animation(.easeOut(duration: 0.16), value: session.toastMessage)
    }

    // MARK: - Unified Top Header

    private var headerBar: some View {
        HStack(spacing: 8) {
            #if os(macOS)
            // Reserve breathing room for macOS traffic-light window buttons aligned flush in `.fullSizeContentView`.
            Color.clear.frame(width: 68, height: 1)
                .allowsHitTesting(false)
            #endif

            // Prev / Next sibling navigation
            if session.items.count > 1 {
                HStack(spacing: 2) {
                    headerIconButton("chevron.left", help: "Previous File (←)", disabled: !session.canGoPrevious) {
                        session.goPrevious()
                    }
                    headerIconButton("chevron.right", help: "Next File (→)", disabled: !session.canGoNext) {
                        session.goNext()
                    }
                }
            }

            // Active file badge (icon + name + path subtitle; draggable directly to Finder or Terminal on macOS!)
            if let item = session.currentItem {
                HStack(spacing: 7) {
                    #if canImport(AppKit)
                    MacDraggableFileIcon(
                        item: item,
                        clipboardService: session.clipboardService
                    )
                    .frame(width: 20, height: 20)
                    .help("Drag file to Finder or Terminal")
                    #else
                    FileIcon(name: item.name, kind: item.iconKind)
                        .frame(width: 18, height: 18)
                    #endif
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 6) {
                            Text(item.name)
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if let idxText = session.indexLabel {
                                Text(idxText)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.primary.opacity(0.08), in: Capsule())
                            }
                        }
                        Text(item.parentDirectory)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
                .layoutPriority(1)
            }

            Spacer(minLength: 8)

            // Mode-specific contextual controls
            contextualControls

            Divider().frame(height: 14)

            // Unified universal actions
            headerIconButton("doc.on.doc", help: "Copy File (⌘C)") {
                session.copyCurrentFile()
            }

            #if canImport(AppKit)
            headerIconButton("arrow.down.circle", help: "Save As…") {
                saveCurrentFileMac()
            }
            #endif

            headerIconButton(
                session.isInfoVisible ? "info.circle.fill" : "info.circle",
                help: "Toggle File Info (I)",
                active: session.isInfoVisible
            ) {
                session.isInfoVisible.toggle()
            }

            #if os(macOS)
            if let onTogglePin {
                headerIconButton(
                    session.isPinned ? "pin.fill" : "pin",
                    help: session.isPinned ? "Unpin from Top" : "Keep Window Always on Top",
                    active: session.isPinned
                ) {
                    onTogglePin()
                }
            }
            #else
            Button("Done", action: onClose)
                .font(.callout.weight(.medium))
            #endif
        }
        .padding(.horizontal, 12)
        #if os(macOS)
        .frame(height: 44)
        .background {
            barBackground
                .overlay(MacHeaderDragArea())
        }
        #else
        .padding(.vertical, 8)
        .background(barBackground)
        #endif
    }

    @ViewBuilder
    private var contextualControls: some View {
        switch session.contentState {
        case .text(let textContent):
            HStack(spacing: 6) {
                if textContent.isMarkdown {
                    Picker("", selection: $session.markdownMode) {
                        Label("Preview", systemImage: "doc.richtext").tag(MarkdownDisplayMode.rendered)
                        Label("Source", systemImage: "chevron.left.forwardslash.chevron.right").tag(MarkdownDisplayMode.source)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 174)
                    .help("Switch Markdown Preview / Source (⌘M)")
                }

                if !textContent.isMarkdown || session.markdownMode == .source {
                    headerIconButton(
                        "text.word.spacing",
                        help: session.wordWrap ? "Disable Word Wrap" : "Enable Word Wrap",
                        active: session.wordWrap
                    ) {
                        session.wordWrap.toggle()
                    }

                    headerIconButton("textformat.size.smaller", help: "Smaller Text (⌘-)") {
                        session.adjustCodeFontSize(delta: -1)
                    }
                    headerIconButton("textformat.size.larger", help: "Larger Text (⌘+)") {
                        session.adjustCodeFontSize(delta: 1)
                    }
                }

                headerIconButton("doc.on.clipboard", help: "Copy Text Content") {
                    session.copyCurrentTextContent()
                }
            }

        case .image:
            HStack(spacing: 2) {
                headerIconButton("rotate.left", help: "Rotate Left ([)") {
                    withAnimation(.snappy(duration: 0.18)) {
                        session.imageTransform.rotateCounterClockwise()
                    }
                }
                headerIconButton("rotate.right", help: "Rotate Right (])") {
                    withAnimation(.snappy(duration: 0.18)) {
                        session.imageTransform.rotateClockwise()
                    }
                }
            }

        default:
            EmptyView()
        }
    }

    private func headerIconButton(
        _ systemName: String,
        help: String,
        active: Bool = false,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(active ? Color.accentColor : Color.primary)
                .frame(width: 26, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(active ? Color.accentColor.opacity(0.14) : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.35 : 1.0)
        .help(help)
        #if os(macOS)
        .focusEffectDisabled()
        #endif
    }

    // MARK: - Unified Content Stage

    @ViewBuilder
    private var contentStage: some View {
        switch session.contentState {
        case .loading(let message):
            VStack(spacing: 12) {
                ProgressView()
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .image(let imgContent):
            ImagePreviewPane(session: session, content: imgContent)

        case .text(let textContent):
            if textContent.isMarkdown && session.markdownMode == .rendered {
                MarkdownPreviewPane(
                    markdown: textContent.text,
                    nodeId: session.currentItem?.nodeId ?? "local",
                    documentDirectory: session.currentItem?.parentDirectory ?? "/",
                    materializer: session.materializer,
                    clipboardService: session.clipboardService,
                    onOpenRelativeLink: { resolvedPath in
                        if let nid = session.currentItem?.nodeId {
                            session.openPath(nodeId: nid, path: resolvedPath)
                        }
                    }
                )
            } else {
                CodePreviewPane(
                    content: textContent,
                    fontSize: session.codeFontSize,
                    wordWrap: session.wordWrap,
                    fontFamily: session.preferences.fontFamily,
                    onLoadFull: { session.loadFullTextFile() }
                )
            }

        case .media(let mediaContent):
            MediaPreviewPane(
                session: session,
                content: mediaContent,
                onSaveAs: {
                    #if canImport(AppKit)
                    saveCurrentFileMac()
                    #endif
                }
            )

        case .pdf(let pdfContent):
            PDFPreviewPane(content: pdfContent)

        case .binary(let binContent):
            if let item = session.currentItem {
                BinaryFallbackPane(
                    item: item,
                    binary: binContent,
                    onCopyFile: { session.copyCurrentFile() },
                    onSaveAs: {
                        #if canImport(AppKit)
                        saveCurrentFileMac()
                        #endif
                    },
                    onTryText: { session.forceViewAsText() }
                )
            }

        case .folderInfo:
            if let item = session.currentItem {
                BinaryFallbackPane(
                    item: item,
                    binary: nil,
                    onCopyFile: { session.copyCurrentFile() },
                    onSaveAs: {
                        #if canImport(AppKit)
                        saveCurrentFileMac()
                        #endif
                    },
                    onTryText: nil
                )
            }

        case .error(let message):
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 32))
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                HStack(spacing: 10) {
                    Button("Retry") { session.reloadCurrent() }
                        .buttonStyle(.borderedProminent)
                    Button("Copy Path") { session.copyCurrentPath() }
                        .buttonStyle(.bordered)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Collapsible Frosted Info Inspector HUD

    private func infoInspectorHUD(for item: PreviewItem) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // Pinned HUD Header
            HStack {
                Text("File Info")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                Button {
                    session.isInfoVisible = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)

            Divider().opacity(0.6)

            // Scrollable metadata fields
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    hudRow("Name", item.name)
                    hudRow("Path", item.path, mono: true)
                    hudRow("Host", item.nodeId == "local" ? "This Mac (Local)" : item.nodeId, mono: item.nodeId != "local")
                    hudRow("Kind", FileTypes.kindText(of: item.name, kind: item.iconKind))
                    if !item.isDirectory {
                        let bytes = resolvedByteSize(for: item)
                        hudRow("Size", "\(FileMetadataFormatter.formatSize(bytes, isDirectory: false)) (\(bytes) B)")
                    }
                    if let mod = item.modifiedDate {
                        hudRow("Modified", FileMetadataFormatter.formatFullDate(mod))
                    }
                    if item.mode > 0 {
                        hudRow("Mode", FileTypes.formatPermissions(item.mode, kind: item.iconKind), mono: true)
                    }
                    if let link = item.symlinkTarget {
                        hudRow("Target", link, mono: true)
                    }

                    // Media-specific metadata sections
                    switch session.contentState {
                    case .image(let img):
                        Divider().opacity(0.5)
                        Text("Image Details")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        hudRow("Dimensions", img.metadata.dimensionsText)
                        if let mp = img.metadata.megapixelsText {
                            hudRow("Resolution", mp)
                        }
                        hudRow("Format", img.metadata.isAnimated ? "\(img.metadata.formatName) (\(img.metadata.frameCount) frames)" : img.metadata.formatName)
                        if let model = img.metadata.colorModel {
                            hudRow("Color", img.metadata.bitDepth.map { "\(model) · \($0)-bit" } ?? model)
                        }
                        if let profile = img.metadata.colorProfile {
                            hudRow("Profile", profile)
                        }
                        if let dpi = img.metadata.dpiWidth {
                            hudRow("DPI", "\(dpi)")
                        }
                        hudRow("Alpha", img.metadata.hasAlpha ? "Yes" : "No")
                        if !img.metadata.exifFields.isEmpty {
                            Divider().opacity(0.5)
                            Text("EXIF")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(Array(img.metadata.exifFields.enumerated()), id: \.offset) { _, pair in
                                hudRow(pair.label, pair.value)
                            }
                        }

                    case .text(let txt):
                        Divider().opacity(0.5)
                        Text("Document")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        hudRow("Language", txt.language)
                        hudRow("Lines", "\(txt.lineCount)")
                        hudRow("Characters", "\(txt.characterCount)")
                        hudRow("Encoding", "UTF-8")

                    case .media:
                        if let meta = session.resolvedMediaMetadata {
                            Divider().opacity(0.5)
                            Text("Media Details")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            hudRow("Duration", meta.durationText)
                            if let res = meta.resolutionText {
                                hudRow("Resolution", res)
                            }
                            if let fps = meta.frameRate {
                                hudRow("Frame Rate", String(format: "%.2f fps", fps))
                            }
                            hudRow("Tracks", [meta.hasVideo ? "Video" : nil, meta.hasAudio ? "Audio" : nil].compactMap { $0 }.joined(separator: " + "))
                        }

                    case .pdf(let pdf):
                        Divider().opacity(0.5)
                        hudRow("Pages", "\(pdf.pageCount)")

                    default:
                        EmptyView()
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
            .scrollContentBackground(.hidden)

            Divider().opacity(0.6)

            // Pinned Action Footer (never clipped!)
            HStack(spacing: 8) {
                Button("Copy Path") { session.copyCurrentPath() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Spacer(minLength: 4)
                Button("Copy File") { session.copyCurrentFile() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
        }
        .frame(width: 272)
        .frame(maxHeight: 500)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.separator.opacity(0.5), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.26), radius: 16, y: 6)
    }

    private func hudRow(_ label: String, _ value: String, mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(mono ? .caption2.monospaced() : .caption)
                .textSelection(.enabled)
                .lineLimit(3)
        }
    }

    private func resolvedByteSize(for item: PreviewItem) -> UInt64 {
        switch session.contentState {
        case .image(let img): return img.metadata.fileSize
        case .text(let txt): return txt.totalSize
        case .binary(let bin): return bin.totalSize
        default: return item.size
        }
    }

    // MARK: - Unified Bottom Status Bar

    private var footerBar: some View {
        HStack(spacing: 12) {
            if let item = session.currentItem {
                switch session.contentState {
                case .image(let img):
                    Text(img.metadata.dimensionsText)
                    Text("·").foregroundStyle(.tertiary)
                    Text(img.metadata.formatName)
                    if img.metadata.isAnimated {
                        Text("(\(img.metadata.frameCount)f)")
                    }
                    Text("·").foregroundStyle(.tertiary)
                    Text(FileMetadataFormatter.formatSize(img.metadata.fileSize, isDirectory: false))
                    if session.imageTransform.normalizedRotationDegrees != 0 {
                        Text("·").foregroundStyle(.tertiary)
                        Text("\(session.imageTransform.normalizedRotationDegrees)°")
                    }

                case .text(let txt):
                    Text(txt.language)
                    Text("·").foregroundStyle(.tertiary)
                    Text("\(txt.lineCount) lines")
                    Text("·").foregroundStyle(.tertiary)
                    Text(FileMetadataFormatter.formatSize(txt.totalSize, isDirectory: false))
                    if txt.isMarkdown {
                        Text("·").foregroundStyle(.tertiary)
                        Text(session.markdownMode == .rendered ? "Rendered" : "Source")
                    }
                    #if os(macOS)
                    if !txt.isMarkdown || session.markdownMode == .source {
                        Text("·").foregroundStyle(.tertiary)
                        Text("⌘F Find")
                    }
                    #endif

                case .media:
                    if let meta = session.resolvedMediaMetadata {
                        if let res = meta.resolutionText {
                            Text(res)
                            Text("·").foregroundStyle(.tertiary)
                        }
                        Text(meta.durationText)
                        if let fps = meta.frameRate {
                            Text("·").foregroundStyle(.tertiary)
                            Text(String(format: "%.0f fps", fps))
                        }
                    } else {
                        Text(item.category == .audio ? "Audio" : "Video")
                    }
                    if item.size > 0 {
                        Text("·").foregroundStyle(.tertiary)
                        Text(FileMetadataFormatter.formatSize(item.size, isDirectory: false))
                    }

                case .pdf(let pdf):
                    Text("PDF")
                    Text("·").foregroundStyle(.tertiary)
                    Text("\(pdf.pageCount) pages")
                    if item.size > 0 {
                        Text("·").foregroundStyle(.tertiary)
                        Text(FileMetadataFormatter.formatSize(item.size, isDirectory: false))
                    }

                default:
                    Text(FileTypes.kindText(of: item.name, kind: item.iconKind))
                    if !item.isDirectory && item.size > 0 {
                        Text("·").foregroundStyle(.tertiary)
                        Text(FileMetadataFormatter.formatSize(item.size, isDirectory: false))
                    }
                }
            }

            Spacer(minLength: 8)

            #if os(macOS)
            if session.items.count > 1 {
                Text("←/→ Navigate · Esc Close")
                    .foregroundStyle(.tertiary)
            } else {
                Text("Esc Close")
                    .foregroundStyle(.tertiary)
            }
            #endif
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(barBackground)
    }

    // MARK: - Save As Helper (macOS)

    #if canImport(AppKit)
    private func saveCurrentFileMac() {
        guard let item = session.currentItem else { return }
        if item.isDirectory {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = "Download Folder Here"
            panel.begin { resp in
                guard resp == .OK, let dir = panel.url else { return }
                let svc = session.transferService
                let ref = item.transferRef
                Task { @MainActor in
                    do {
                        _ = try await svc.downloadItems([ref], to: dir)
                        session.showToast("Saved \(item.name)")
                    } catch {
                        session.showToast("Save failed: \(error.localizedDescription)")
                    }
                }
            }
        } else {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = item.name
            panel.begin { resp in
                guard resp == .OK, let dest = panel.url else { return }
                let mat = session.materializer
                let ref = item.transferRef
                Task { @MainActor in
                    do {
                        let local = try await mat.materialize(ref, trackTransfer: true)
                        let fm = FileManager.default
                        if fm.fileExists(atPath: dest.path) {
                            try fm.removeItem(at: dest)
                        }
                        try fm.copyItem(at: local, to: dest)
                        session.showToast("Saved \(dest.lastPathComponent)")
                    } catch {
                        session.showToast("Save failed: \(error.localizedDescription)")
                    }
                }
            }
        }
    }
    #endif
}

#if canImport(AppKit)
/// Lets the user drag the floating preview window smoothly by grabbing any empty part of its header bar,
/// while keeping `isMovableByWindowBackground = false` so image panning & text selection never fight window movement.
private struct MacHeaderDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        HeaderDragNSView()
    }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class HeaderDragNSView: NSView {
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                window?.zoom(nil)
            } else {
                window?.performDrag(with: event)
            }
        }
    }
}

/// Draggable file icon inside the floating preview header: drag directly out to Finder/Chrome/Slack
/// (lazy on-demand `NSFilePromiseProvider`) or into NyaTerminal's Terminal (zero-download file ref)!
private struct MacDraggableFileIcon: NSViewRepresentable {
    let item: PreviewItem
    let clipboardService: FileClipboardService

    func makeNSView(context: Context) -> DraggableIconNSView {
        let view = DraggableIconNSView()
        view.configure(item: item, clipboardService: clipboardService)
        return view
    }

    func updateNSView(_ view: DraggableIconNSView, context: Context) {
        view.configure(item: item, clipboardService: clipboardService)
    }

    final class DraggableIconNSView: NSView, NSDraggingSource {
        private let imageView = NSImageView()
        private var currentItem: PreviewItem?
        private var clipboardService: FileClipboardService?
        private var mouseDownEvent: NSEvent?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            imageView.imageScaling = .scaleProportionallyUpOrDown
            imageView.translatesAutoresizingMaskIntoConstraints = false
            addSubview(imageView)
            NSLayoutConstraint.activate([
                imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
                imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
                imageView.topAnchor.constraint(equalTo: topAnchor),
                imageView.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        func configure(item: PreviewItem, clipboardService: FileClipboardService) {
            self.currentItem = item
            self.clipboardService = clipboardService
            self.imageView.image = FileTypes.nsIcon(for: item.name, kind: item.iconKind)
        }

        override func mouseDown(with event: NSEvent) {
            mouseDownEvent = event
        }

        override func mouseDragged(with event: NSEvent) {
            guard let start = mouseDownEvent,
                  let item = currentItem,
                  let clipboardService
            else { return }
            let dx = event.locationInWindow.x - start.locationInWindow.x
            let dy = event.locationInWindow.y - start.locationInWindow.y
            guard hypot(dx, dy) >= 3 else { return }
            mouseDownEvent = nil

            let writer = clipboardService.makeDragOutWriter(for: item.transferRef)
            let dragItem = NSDraggingItem(pasteboardWriter: writer)
            let icon = FileTypes.largeNSIcon(for: item.name, kind: item.iconKind, size: 32)
            dragItem.setDraggingFrame(NSRect(x: -6, y: -6, width: 32, height: 32), contents: icon)
            beginDraggingSession(with: [dragItem], event: start, source: self)
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            .copy
        }
    }
}
#endif
