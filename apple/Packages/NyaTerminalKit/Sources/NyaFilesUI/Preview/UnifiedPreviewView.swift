import NyaCore
import SwiftUI

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// The single, unified, non-fragmented Built-in Preview UI rendered inside our macOS floating popup
/// panel and iOS native preview sheet. Seamlessly switches across Image, Code/Text, Markdown
/// (Rendered ↔ Source), Video, Audio, PDF, and Binary/Folder Inspector without ever tearing down chrome.
public struct UnifiedPreviewView: View {
    @Bindable var session: PreviewSession
    let onClose: () -> Void
    let onTogglePin: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    #if !os(macOS)
    @State private var shareTarget: IOSShareTarget?
    #endif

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
        #if os(macOS)
        macOSBody
        #else
        iOSBody
        #endif
    }

    // MARK: - macOS Floating Panel Body

    #if os(macOS)
    private var macOSBody: some View {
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

                toastOverlay(bottomPadding: 58)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider().opacity(0.55)
            footerBar
        }
        .background(surfaceBackground)
        .ignoresSafeArea(.container, edges: .top)
        .animation(.easeOut(duration: 0.16), value: session.isInfoVisible)
        .animation(.easeOut(duration: 0.16), value: session.toastMessage)
    }
    #endif

    // MARK: - iOS Commercial-Grade Mobile Previewer

    #if !os(macOS)
    private var iOSBody: some View {
        NavigationStack {
            ZStack {
                contentStage
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(surfaceBackground)

                toastOverlay(bottomPadding: 18)
            }
            .background(surfaceBackground)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                iOSBottomBar
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done", action: onClose)
                        .fontWeight(.medium)
                }

                ToolbarItem(placement: .principal) {
                    if let item = session.currentItem {
                        VStack(spacing: 1) {
                            Text(item.name)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(iOSHeaderSubtitle(for: item))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }

                ToolbarItemGroup(placement: .primaryAction) {
                    if let item = session.currentItem, !item.isDirectory {
                        Button {
                            shareCurrentFileIOS()
                        } label: {
                            if session.isPreparingShare {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "square.and.arrow.up")
                            }
                        }
                        .disabled(session.isPreparingShare)
                        .accessibilityLabel("Share")
                    }

                    Menu {
                        iOSMoreMenuContent
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("More Options")
                }
            }
            .sheet(isPresented: $session.isInfoVisible) {
                if let item = session.currentItem {
                    iOSInfoSheet(for: item)
                        .presentationDetents([.medium, .large])
                        .presentationDragIndicator(.visible)
                }
            }
            .sheet(item: $shareTarget) { target in
                IOSShareActivitySheet(url: target.url)
                    .presentationDetents([.medium, .large])
            }
            .animation(.easeOut(duration: 0.16), value: session.toastMessage)
        }
    }

    private func iOSHeaderSubtitle(for item: PreviewItem) -> String {
        var parts: [String] = []
        if let idx = session.indexLabel {
            parts.append(idx)
        }
        switch session.contentState {
        case .image(let img):
            parts.append(img.metadata.dimensionsText)
            parts.append(FileMetadataFormatter.formatSize(img.metadata.fileSize, isDirectory: false))
        case .text(let txt):
            parts.append(txt.language)
            let lines = txt.displayedLineCount(formatted: session.formatJSON)
            parts.append("\(lines) \(lines == 1 ? "line" : "lines")")
        case .media:
            if let meta = session.resolvedMediaMetadata {
                if let res = meta.resolutionText { parts.append(res) }
                parts.append(meta.durationText)
            } else if item.size > 0 {
                parts.append(FileMetadataFormatter.formatSize(item.size, isDirectory: false))
            }
        case .pdf(let pdf):
            parts.append("\(pdf.pageCount) \(pdf.pageCount == 1 ? "page" : "pages")")
            if item.size > 0 {
                parts.append(FileMetadataFormatter.formatSize(item.size, isDirectory: false))
            }
        default:
            if !item.isDirectory {
                let bytes = resolvedByteSize(for: item)
                if bytes > 0 {
                    parts.append(FileMetadataFormatter.formatSize(bytes, isDirectory: false))
                }
            } else {
                parts.append(item.parentDirectory)
            }
        }
        return parts.isEmpty ? item.parentDirectory : parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var iOSMoreMenuContent: some View {
        switch session.contentState {
        case .text(let txt):
            if txt.supportsRenderedMode {
                Picker("View Mode", selection: $session.documentMode) {
                    Label("Rendered Preview", systemImage: txt.isHTML ? "globe" : "doc.richtext").tag(DocumentDisplayMode.rendered)
                    Label("Source Code", systemImage: "chevron.left.forwardslash.chevron.right").tag(DocumentDisplayMode.source)
                }
                Divider()
            }

            if txt.isHTML && session.documentMode == .rendered {
                Toggle(isOn: $session.htmlJavaScriptEnabled) {
                    Label("Enable JavaScript", systemImage: "curlybraces")
                }
                Divider()
            }

            if txt.supportsRenderedMode && session.documentMode == .rendered,
               let web = session.activeWebController {
                Section("Zoom") {
                    Button { web.zoomIn() } label: {
                        Label("Zoom In", systemImage: "plus.magnifyingglass")
                    }
                    Button { web.zoomOut() } label: {
                        Label("Zoom Out", systemImage: "minus.magnifyingglass")
                    }
                    if abs(web.pageZoom - 1.0) > 0.01 {
                        Button { web.resetZoom() } label: {
                            Label("Reset Zoom (\(Int((web.pageZoom * 100).rounded()))%)", systemImage: "1.magnifyingglass")
                        }
                    }
                }
            }

            Button {
                session.triggerFind()
            } label: {
                Label("Find in File", systemImage: "magnifyingglass")
            }

            if !txt.supportsRenderedMode || session.documentMode == .source {
                if txt.canFormatJSON {
                    Toggle(isOn: $session.formatJSON) {
                        Label("Format JSON", systemImage: "curlybraces")
                    }
                }
                Toggle(isOn: $session.wordWrap) {
                    Label("Word Wrap", systemImage: "text.word.spacing")
                }
            }

            Divider()

            Button {
                session.copyCurrentTextContent()
            } label: {
                Label("Copy Text", systemImage: "doc.on.clipboard")
            }

        case .image(let img):
            Button {
                session.imageTransform.rotateCounterClockwise()
            } label: {
                Label("Rotate Left", systemImage: "rotate.left")
            }
            Button {
                session.imageTransform.rotateClockwise()
            } label: {
                Label("Rotate Right", systemImage: "rotate.right")
            }
            Button {
                session.imageTransform.toggleFlipHorizontal()
            } label: {
                Label("Flip Horizontal", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right")
            }
            Button {
                toggleIOSImageFitOrActual()
            } label: {
                Label(
                    session.imageTransform.isFitMode ? "Zoom to Actual Size" : "Fit to Screen",
                    systemImage: session.imageTransform.isFitMode ? "plus.magnifyingglass" : "arrow.up.left.and.arrow.down.right"
                )
            }
            if !session.imageTransform.isDefaultView {
                Button {
                    session.imageTransform.resetAll()
                } label: {
                    Label("Reset View", systemImage: "arrow.counterclockwise")
                }
            }
            Divider()
            if !img.isSVG {
                Button {
                    session.copyCurrentFile()
                } label: {
                    Label("Copy Image", systemImage: "photo.on.rectangle")
                }
            }

        case .pdf:
            Button {
                session.triggerFind()
            } label: {
                Label("Find in PDF", systemImage: "magnifyingglass")
            }

        default:
            EmptyView()
        }

        Button {
            session.copyCurrentPath()
        } label: {
            Label("Copy Path", systemImage: "link")
        }

        if let item = session.currentItem, session.onOpenDirectory != nil {
            Button {
                let nid = item.nodeId
                let dir = item.isDirectory ? item.path : item.parentDirectory
                session.onOpenDirectory?(nid, dir)
            } label: {
                Label("Show in Files", systemImage: "folder")
            }
        }

        Divider()

        Button {
            session.isInfoVisible = true
        } label: {
            Label("File Info", systemImage: "info.circle")
        }

        Button {
            session.reloadCurrent()
        } label: {
            Label("Reload", systemImage: "arrow.clockwise")
        }
    }

    private var iOSBottomBar: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 4) {
                if session.items.count > 1 {
                    HStack(spacing: 2) {
                        iOSToolbarButton("chevron.left", disabled: !session.canGoPrevious, label: "Previous File") {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            session.goPrevious()
                        }
                        iOSToolbarButton("chevron.right", disabled: !session.canGoNext, label: "Next File") {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            session.goNext()
                        }
                    }
                }

                Spacer(minLength: 4)

                iOSBottomCenterControls

                Spacer(minLength: 4)

                iOSToolbarButton(
                    session.isInfoVisible ? "info.circle.fill" : "info.circle",
                    active: session.isInfoVisible,
                    label: "File Info"
                ) {
                    session.isInfoVisible.toggle()
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
        }
        .background(.bar)
    }

    @ViewBuilder
    private var iOSBottomCenterControls: some View {
        switch session.contentState {
        case .text(let txt):
            if txt.supportsRenderedMode {
                HStack(spacing: 4) {
                    if txt.isHTML && session.documentMode == .rendered,
                       let web = session.activeWebController,
                       web.canGoBack || web.canGoForward {
                        iOSToolbarButton("chevron.backward", disabled: !web.canGoBack, label: "Back") {
                            web.goBack()
                        }
                        iOSToolbarButton("chevron.forward", disabled: !web.canGoForward, label: "Forward") {
                            web.goForward()
                        }
                    }

                    Picker("", selection: $session.documentMode) {
                        Text("Preview").tag(DocumentDisplayMode.rendered)
                        Text("Source").tag(DocumentDisplayMode.source)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 156)

                    iOSToolbarButton("magnifyingglass", label: "Find in File") {
                        session.triggerFind()
                    }
                }
            } else {
                HStack(spacing: 4) {
                    iOSToolbarButton("magnifyingglass", label: "Find in File") {
                        session.triggerFind()
                    }
                    if txt.canFormatJSON {
                        iOSToolbarButton("curlybraces", active: session.formatJSON, label: "Format JSON") {
                            session.formatJSON.toggle()
                        }
                    }
                    iOSToolbarButton("text.word.spacing", active: session.wordWrap, label: "Word Wrap") {
                        session.wordWrap.toggle()
                    }
                }
            }

        case .image:
            HStack(spacing: 4) {
                Button {
                    toggleIOSImageFitOrActual()
                } label: {
                    Text(session.imageTransform.isFitMode ? "Fit" : "\(Int((session.imageTransform.scale * 100).rounded()))%")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(session.imageTransform.isFitMode ? Color.primary : Color.accentColor)
                        .padding(.horizontal, 10)
                        .frame(minWidth: 48, minHeight: 34)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                }
                .buttonStyle(.plain)

                iOSToolbarButton("rotate.right", label: "Rotate Right") {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    session.imageTransform.rotateClockwise()
                }

                if !session.imageTransform.isDefaultView {
                    iOSToolbarButton("arrow.counterclockwise", label: "Reset View") {
                        session.imageTransform.resetAll()
                    }
                }
            }

        case .pdf(let pdf):
            Text("\(pdf.pageCount) \(pdf.pageCount == 1 ? "page" : "pages")")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)

        case .media:
            if let meta = session.resolvedMediaMetadata {
                Text(meta.durationText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

        default:
            if let item = session.currentItem {
                Text(FileTypes.kindText(of: item.name, kind: item.iconKind))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private func iOSToolbarButton(
        _ systemName: String,
        active: Bool = false,
        disabled: Bool = false,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(active ? Color.accentColor : Color.primary)
                .frame(width: 42, height: 40)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(active ? Color.accentColor.opacity(0.14) : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.35 : 1.0)
        .accessibilityLabel(label)
    }

    private func toggleIOSImageFitOrActual() {
        if session.imageTransform.isFitMode {
            let target: CGFloat = session.imageTransform.fitScale >= 0.95 ? 2.0 : 1.0
            session.imageTransform.setScale(target)
        } else {
            session.imageTransform.fitToWindow()
        }
    }

    private func shareCurrentFileIOS() {
        guard !session.isPreparingShare else { return }
        let wasInfoOpen = session.isInfoVisible
        if wasInfoOpen {
            session.isInfoVisible = false
        }
        Task { @MainActor in
            do {
                let localURL = try await session.materializeForShare()
                if wasInfoOpen {
                    try? await Task.sleep(nanoseconds: 280_000_000)
                }
                shareTarget = IOSShareTarget(url: localURL)
            } catch {
                session.showToast("Share failed: \(error.localizedDescription)")
            }
        }
    }

    private func iOSInfoSheet(for item: PreviewItem) -> some View {
        NavigationStack {
            List {
                Section("General") {
                    iOSInfoRow("Name", item.name)
                    iOSInfoRow("Path", item.path, mono: true)
                    iOSInfoRow("Host", item.nodeId, mono: true)
                    iOSInfoRow("Kind", FileTypes.kindText(of: item.name, kind: item.iconKind))
                    if !item.isDirectory {
                        let bytes = resolvedByteSize(for: item)
                        iOSInfoRow("Size", "\(FileMetadataFormatter.formatSize(bytes, isDirectory: false)) (\(bytes) B)")
                    }
                    if let mod = item.modifiedDate {
                        iOSInfoRow("Modified", FileMetadataFormatter.formatFullDate(mod))
                    }
                    if item.mode > 0 {
                        iOSInfoRow("Permissions", FileTypes.formatPermissions(item.mode, kind: item.iconKind), mono: true)
                    }
                    if let link = item.symlinkTarget {
                        iOSInfoRow("Symlink Target", link, mono: true)
                    }
                }

                switch session.contentState {
                case .image(let img):
                    Section("Image Details") {
                        iOSInfoRow("Dimensions", img.metadata.dimensionsText)
                        if let mp = img.metadata.megapixelsText {
                            iOSInfoRow("Resolution", mp)
                        }
                        iOSInfoRow(
                            "Format",
                            img.metadata.isAnimated ? "\(img.metadata.formatName) (\(img.metadata.frameCount) frames)" : img.metadata.formatName
                        )
                        if let model = img.metadata.colorModel {
                            iOSInfoRow("Color", img.metadata.bitDepth.map { "\(model) · \($0)-bit" } ?? model)
                        }
                        if let profile = img.metadata.colorProfile {
                            iOSInfoRow("Profile", profile)
                        }
                        if let dpi = img.metadata.dpiWidth {
                            iOSInfoRow("DPI", "\(dpi)")
                        }
                        iOSInfoRow("Alpha Channel", img.metadata.hasAlpha ? "Yes" : "No")
                    }
                    if !img.metadata.exifFields.isEmpty {
                        Section("EXIF") {
                            ForEach(Array(img.metadata.exifFields.enumerated()), id: \.offset) { _, pair in
                                iOSInfoRow(pair.label, pair.value)
                            }
                        }
                    }

                case .text(let txt):
                    Section("Document") {
                        iOSInfoRow("Language", txt.language)
                        iOSInfoRow("Lines", "\(txt.displayedLineCount(formatted: session.formatJSON))")
                        if txt.canFormatJSON && session.formatJSON {
                            iOSInfoRow("Raw Lines", "\(txt.lineCount)")
                        }
                        iOSInfoRow("Characters", "\(txt.characterCount)")
                        iOSInfoRow("Encoding", "UTF-8")
                    }

                case .media:
                    if let meta = session.resolvedMediaMetadata {
                        Section("Media Details") {
                            iOSInfoRow("Duration", meta.durationText)
                            if let res = meta.resolutionText {
                                iOSInfoRow("Resolution", res)
                            }
                            if let fps = meta.frameRate {
                                iOSInfoRow("Frame Rate", String(format: "%.2f fps", fps))
                            }
                            iOSInfoRow("Tracks", [meta.hasVideo ? "Video" : nil, meta.hasAudio ? "Audio" : nil].compactMap { $0 }.joined(separator: " + "))
                        }
                    }

                case .pdf(let pdf):
                    Section("PDF") {
                        iOSInfoRow("Pages", "\(pdf.pageCount)")
                    }

                default:
                    EmptyView()
                }

                Section {
                    if !item.isDirectory {
                        Button {
                            shareCurrentFileIOS()
                        } label: {
                            Label("Share / Save to Files…", systemImage: "square.and.arrow.up")
                        }
                    }
                    Button {
                        session.copyCurrentPath()
                        session.isInfoVisible = false
                    } label: {
                        Label("Copy Path", systemImage: "link")
                    }
                    if case .text = session.contentState {
                        Button {
                            session.copyCurrentTextContent()
                            session.isInfoVisible = false
                        } label: {
                            Label("Copy Text", systemImage: "doc.on.clipboard")
                        }
                    } else if case .image(let img) = session.contentState, !img.isSVG {
                        Button {
                            session.copyCurrentFile()
                            session.isInfoVisible = false
                        } label: {
                            Label("Copy Image", systemImage: "photo.on.rectangle")
                        }
                    }
                    if session.onOpenDirectory != nil {
                        Button {
                            let nid = item.nodeId
                            let dir = item.isDirectory ? item.path : item.parentDirectory
                            session.isInfoVisible = false
                            session.onOpenDirectory?(nid, dir)
                        } label: {
                            Label("Show in Files", systemImage: "folder")
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("File Info")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { session.isInfoVisible = false }
                }
            }
        }
    }

    private func iOSInfoRow(_ label: String, _ value: String, mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(mono ? .footnote.monospaced() : .subheadline)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
        }
        .padding(.vertical, 1)
    }
    #endif

    // MARK: - Shared Toast Overlay

    @ViewBuilder
    private func toastOverlay(bottomPadding: CGFloat) -> some View {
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
                .padding(.bottom, bottomPadding)
            }
            .frame(maxWidth: .infinity)
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }

    // MARK: - macOS Unified Top Header

    #if os(macOS)
    private var headerBar: some View {
        HStack(spacing: 8) {
            // Reserve breathing room for macOS traffic-light window buttons aligned flush in `.fullSizeContentView`.
            Color.clear.frame(width: 68, height: 1)
                .allowsHitTesting(false)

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
                    MacDraggableFileIcon(
                        item: item,
                        clipboardService: session.clipboardService
                    )
                    .frame(width: 20, height: 20)
                    .help("Drag file to Finder or Terminal")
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

            headerIconButton("arrow.down.circle", help: "Save As…") {
                saveCurrentFileMac()
            }

            headerIconButton(
                session.isInfoVisible ? "info.circle.fill" : "info.circle",
                help: "Toggle File Info (I)",
                active: session.isInfoVisible
            ) {
                session.isInfoVisible.toggle()
            }

            if let onTogglePin {
                headerIconButton(
                    session.isPinned ? "pin.fill" : "pin",
                    help: session.isPinned ? "Unpin from Top" : "Keep Window Always on Top",
                    active: session.isPinned
                ) {
                    onTogglePin()
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .background {
            barBackground
                .overlay(MacHeaderDragArea())
        }
    }

    @ViewBuilder
    private var contextualControls: some View {
        switch session.contentState {
        case .text(let textContent):
            HStack(spacing: 6) {
                if textContent.supportsRenderedMode {
                    if textContent.isHTML && session.documentMode == .rendered,
                       let web = session.activeWebController,
                       web.canGoBack || web.canGoForward {
                        HStack(spacing: 2) {
                            headerIconButton("chevron.backward", help: "Back", disabled: !web.canGoBack) {
                                web.goBack()
                            }
                            headerIconButton("chevron.forward", help: "Forward", disabled: !web.canGoForward) {
                                web.goForward()
                            }
                        }
                    }

                    Picker("", selection: $session.documentMode) {
                        Label("Preview", systemImage: textContent.isHTML ? "globe" : "doc.richtext")
                            .tag(DocumentDisplayMode.rendered)
                        Label("Source", systemImage: "chevron.left.forwardslash.chevron.right")
                            .tag(DocumentDisplayMode.source)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 174)
                    .help("Switch Preview / Source (⌘M)")
                }

                if textContent.isHTML && session.documentMode == .rendered {
                    headerIconButton(
                        "curlybraces",
                        help: session.htmlJavaScriptEnabled
                            ? "JavaScript Enabled (Click to Disable)"
                            : "JavaScript Disabled (Click to Enable)",
                        active: session.htmlJavaScriptEnabled
                    ) {
                        session.htmlJavaScriptEnabled.toggle()
                        session.showToast(session.htmlJavaScriptEnabled ? "JavaScript enabled" : "JavaScript disabled")
                    }

                    headerIconButton("arrow.clockwise", help: "Reload Page (⌘R)") {
                        session.reloadCurrent()
                    }
                }

                if textContent.supportsRenderedMode && session.documentMode == .rendered {
                    headerIconButton("magnifyingglass", help: "Find in Page (⌘F)") {
                        session.webController.openFind()
                    }
                }

                if !textContent.supportsRenderedMode || session.documentMode == .source {
                    headerIconButton("magnifyingglass", help: "Find in File (⌘F)") {
                        session.triggerFind()
                    }

                    if textContent.canFormatJSON {
                        headerIconButton(
                            "curlybraces",
                            help: session.formatJSON ? "Show Raw JSON" : "Format JSON",
                            active: session.formatJSON
                        ) {
                            session.formatJSON.toggle()
                        }
                    }

                    headerIconButton(
                        "text.word.spacing",
                        help: session.wordWrap ? "Disable Word Wrap" : "Enable Word Wrap",
                        active: session.wordWrap
                    ) {
                        session.wordWrap.toggle()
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

        case .pdf:
            headerIconButton("magnifyingglass", help: "Find in PDF (⌘F)") {
                session.triggerFind()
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
        .focusEffectDisabled()
    }
    #endif

    // MARK: - Unified Content Stage

    @ViewBuilder
    private var contentStage: some View {
        switch session.contentState {
        case .idle:
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)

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
            if textContent.isMarkdown && session.documentMode == .rendered,
               let item = session.currentItem {
                MarkdownPreviewPane(
                    session: session,
                    content: textContent,
                    item: item,
                    onLoadFull: { session.loadFullTextFile() }
                )
            } else if textContent.isHTML && session.documentMode == .rendered,
                      let item = session.currentItem {
                HTMLPreviewPane(session: session, item: item)
            } else {
                CodePreviewPane(
                    content: textContent,
                    isFormatted: session.formatJSON && textContent.canFormatJSON,
                    fontSize: session.codeFontSize,
                    wordWrap: session.wordWrap,
                    fontFamily: session.preferences.fontFamily,
                    findTriggerToken: session.findTriggerToken,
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
                    #else
                    shareCurrentFileIOS()
                    #endif
                }
            )

        case .pdf(let pdfContent):
            PDFPreviewPane(content: pdfContent, findTriggerToken: session.findTriggerToken)

        case .binary(let binContent):
            if let item = session.currentItem {
                BinaryFallbackPane(
                    item: item,
                    binary: binContent,
                    onCopyFile: { session.copyCurrentFile() },
                    onSaveAs: {
                        #if canImport(AppKit)
                        saveCurrentFileMac()
                        #else
                        shareCurrentFileIOS()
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
                        #else
                        shareCurrentFileIOS()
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

    // MARK: - macOS Collapsible Frosted Info Inspector HUD

    #if os(macOS)
    private func infoInspectorHUD(for item: PreviewItem) -> some View {
        VStack(alignment: .leading, spacing: 0) {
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

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    hudRow("Name", item.name)
                    hudRow("Path", item.path, mono: true)
                    hudRow("Host", item.nodeId, mono: true)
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
                        hudRow("Lines", "\(txt.displayedLineCount(formatted: session.formatJSON))")
                        if txt.canFormatJSON && session.formatJSON {
                            hudRow("Raw Lines", "\(txt.lineCount)")
                        }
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
    #endif

    private func resolvedByteSize(for item: PreviewItem) -> UInt64 {
        switch session.contentState {
        case .image(let img): return img.metadata.fileSize
        case .text(let txt): return txt.totalSize
        case .binary(let bin): return bin.totalSize
        default: return item.size
        }
    }

    // MARK: - macOS Bottom Status Bar

    #if os(macOS)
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
                    let lines = txt.displayedLineCount(formatted: session.formatJSON)
                    Text(txt.language)
                    Text("·").foregroundStyle(.tertiary)
                    Text("\(lines) \(lines == 1 ? "line" : "lines")")
                    Text("·").foregroundStyle(.tertiary)
                    Text(FileMetadataFormatter.formatSize(txt.totalSize, isDirectory: false))
                    if txt.canFormatJSON && session.formatJSON {
                        Text("·").foregroundStyle(.tertiary)
                        Text("Formatted")
                    }
                    if txt.supportsRenderedMode {
                        Text("·").foregroundStyle(.tertiary)
                        Text(session.documentMode == .rendered ? "Rendered" : "Source")
                    }
                    if txt.isHTML && session.documentMode == .rendered {
                        Text("·").foregroundStyle(.tertiary)
                        Text(session.htmlJavaScriptEnabled ? "JS On" : "JS Off")
                    }
                    if txt.supportsRenderedMode && session.documentMode == .rendered,
                       let web = session.activeWebController,
                       abs(web.pageZoom - 1.0) > 0.01 {
                        Text("·").foregroundStyle(.tertiary)
                        Text("\(Int((web.pageZoom * 100).rounded()))%")
                    }
                    Text("·").foregroundStyle(.tertiary)
                    Text("⌘F Find")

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

            if session.items.count > 1 {
                Text("←/→ Navigate · Esc Close")
                    .foregroundStyle(.tertiary)
            } else {
                Text("Esc Close")
                    .foregroundStyle(.tertiary)
            }
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(barBackground)
    }

    // MARK: - Save As Helper (macOS)

    private func previewHostWindow() -> NSWindow? {
        if let match = NSApp.windows.first(where: { $0.identifier == FilePreviewCoordinator.previewWindowIdentifier && $0.isVisible }) {
            return match
        }
        return NSApp.keyWindow ?? NSApp.mainWindow
    }

    private func presentSaveOrOpenPanel(
        _ panel: NSSavePanel,
        completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void
    ) {
        if let host = previewHostWindow(), host.attachedSheet == nil {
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

    private func saveCurrentFileMac() {
        guard let item = session.currentItem else { return }
        if item.isDirectory {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = "Download Folder Here"
            presentSaveOrOpenPanel(panel) { resp in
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
            presentSaveOrOpenPanel(panel) { resp in
                guard resp == .OK, let dest = panel.url else { return }
                let mat = session.materializer
                let ref = item.transferRef
                Task { @MainActor in
                    do {
                        let local = try await mat.materialize(ref, trackTransfer: true)
                        let fm = FileManager.default
                        // Atomic sibling temp copy + replaceItemAt so an interrupted copy never destroys
                        // an existing destination file.
                        let parentDir = dest.deletingLastPathComponent()
                        let tempDest = parentDir.appendingPathComponent(".\(dest.lastPathComponent).nya-save-\(UUID().uuidString)")
                        try fm.copyItem(at: local, to: tempDest)
                        do {
                            if fm.fileExists(atPath: dest.path) {
                                _ = try fm.replaceItemAt(dest, withItemAt: tempDest)
                            } else {
                                try fm.moveItem(at: tempDest, to: dest)
                            }
                        } catch {
                            try? fm.removeItem(at: tempDest)
                            throw error
                        }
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

#if !os(macOS)
private struct IOSShareTarget: Identifiable {
    let id = UUID()
    let url: URL
}

struct IOSShareActivitySheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#endif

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
