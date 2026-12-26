import Foundation
import ImageIO
import NyaCore
import Observation
import PDFKit
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Unified Preview controller shared across macOS floating popup and iOS preview sheet.
/// Handles ALL file types (Image, Text/Code, Markdown, Video, Audio, PDF, Binary, Folder) in one
/// cohesive, non-fragmented session with sibling prev/next navigation, caching, and prefetching.
@MainActor
@Observable
public final class PreviewSession {
    public let backend: any FileBackendProtocol
    public let materializer: FileMaterializer
    public let transferService: FileTransferService
    public let clipboardService: FileClipboardService
    public let preferences: AppPreferences

    public private(set) var items: [PreviewItem] = []
    public private(set) var currentIndex: Int = 0
    public private(set) var contentState: PreviewContentState = .loading("Loading…")
    public private(set) var toastMessage: String?

    public var isInfoVisible: Bool = false
    public var isPinned: Bool = false
    public var documentMode: DocumentDisplayMode = .rendered {
        didSet {
            if documentMode == .source {
                _webController?.stopAndClear()
            }
        }
    }
    /// Backwards-compatible alias forwarding to unified `documentMode` (shared by Markdown & HTML).
    public var markdownMode: MarkdownDisplayMode {
        get { documentMode }
        set { documentMode = newValue }
    }
    public var htmlJavaScriptEnabled: Bool = false
    public var formatJSON: Bool = false
    #if os(iOS)
    public var wordWrap: Bool = true
    #else
    public var wordWrap: Bool = false
    #endif
    /// Code preview font size strictly follows Settings (`AppPreferences.fontSize`).
    public var codeFontSize: CGFloat {
        CGFloat(preferences.fontSize)
    }
    public var imageTransform = ImageTransformState()
    public private(set) var findTriggerToken: UInt64 = 0
    public private(set) var webReloadToken: UInt64 = 0
    public var isPreparingShare: Bool = false

    /// Observable backing slot so header/footer toolbars update reactively on first web document open.
    private var _webController: PreviewWebController?

    /// Lazily instantiated unified WebKit controller (zero WebKit overhead until Markdown or HTML is previewed).
    /// Callbacks are wired once here using `[weak self]` to guarantee zero retain cycles.
    public var webController: PreviewWebController {
        if let existing = _webController { return existing }
        let created = PreviewWebController(backend: backend)
        created.onOpenRemoteFile = { [weak self] nodeId, remotePath in
            self?.openRelativeLink(nodeId: nodeId, remotePath: remotePath)
        }
        created.onCopyText = { [weak self] text, toast in
            self?.clipboardService.copyText(text)
            self?.showToast(toast)
        }
        created.onCopyRemoteImage = { [weak self] nodeId, remotePath in
            self?.copyRemoteImageToPasteboard(nodeId: nodeId, remotePath: remotePath)
        }
        created.onShowToast = { [weak self] msg in
            self?.showToast(msg)
        }
        _webController = created
        return created
    }

    /// Returns the web controller only if it has already been initialized.
    public var activeWebController: PreviewWebController? {
        _webController
    }

    public var isShowingRenderedWebDocument: Bool {
        if case .text(let txt) = contentState, txt.supportsRenderedMode, documentMode == .rendered {
            return true
        }
        return false
    }

    /// Live media metadata reported asynchronously by `MediaPreviewPane` once AVAsset inspects tracks.
    public var resolvedMediaMetadata: MediaMetadata?

    /// Optional callback allowing `MarkdownPreviewPane` relative links or directory jumps to open seamlessly.
    @ObservationIgnored public var onOpenDirectory: ((String, String) -> Void)?

    public static let initialTextChunkBytes: UInt32 = 512 * 1024
    public static let maxFullTextBytes: UInt64 = 16 * 1024 * 1024
    public static let smallMediaDownloadThreshold: UInt64 = 12 * 1024 * 1024
    public static let imagePrefetchLimitBytes: UInt64 = 20 * 1024 * 1024
    public static let maxImageBytes: UInt64 = 128 * 1024 * 1024
    public static let maxPDFBytes: UInt64 = 128 * 1024 * 1024

    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var siblingsTask: Task<Void, Never>?
    @ObservationIgnored private var linkProbeTask: Task<Void, Never>?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var loadGeneration: UInt64 = 0

    public convenience init(store: FleetStore) {
        self.init(
            backend: store.fileBackend,
            materializer: store.fileMaterializer,
            transferService: store.fileTransfer,
            clipboardService: store.fileClipboard,
            preferences: store.preferences
        )
    }

    public init(
        backend: any FileBackendProtocol,
        materializer: FileMaterializer,
        transferService: FileTransferService,
        clipboardService: FileClipboardService,
        preferences: AppPreferences
    ) {
        self.backend = backend
        self.materializer = materializer
        self.transferService = transferService
        self.clipboardService = clipboardService
        self.preferences = preferences
    }

    deinit {
        loadTask?.cancel()
        siblingsTask?.cancel()
        linkProbeTask?.cancel()
        toastTask?.cancel()
    }

    // MARK: - Current Item & Sibling Navigation

    public var currentItem: PreviewItem? {
        guard items.indices.contains(currentIndex) else { return nil }
        return items[currentIndex]
    }

    public var canGoPrevious: Bool {
        currentIndex > 0 && items.count > 1
    }

    public var canGoNext: Bool {
        currentIndex + 1 < items.count && items.count > 1
    }

    public var indexLabel: String? {
        guard items.count > 1 else { return nil }
        return "\(currentIndex + 1) / \(items.count)"
    }

    /// Opens a target file alongside its directory siblings (standard File Manager entry point).
    public func open(items newItems: [PreviewItem], selected: PreviewItem, highlightLine: Int? = nil) {
        siblingsTask?.cancel()
        linkProbeTask?.cancel()
        let list = newItems.isEmpty ? [selected] : (newItems.contains(where: { $0.id == selected.id }) ? newItems : [selected] + newItems)
        self.items = list
        self.currentIndex = list.firstIndex(where: { $0.id == selected.id }) ?? 0
        loadCurrent(highlightLine: highlightLine, forceAsText: false, forceRefresh: false)
    }

    /// Opens a standalone path (e.g. from a terminal `file:line` click or relative Markdown link).
    /// Also populates sibling files in the parent directory asynchronously so `←`/`→` works seamlessly!
    public func openPath(nodeId: String, path: String, highlightLine: Int? = nil) {
        linkProbeTask?.cancel()
        let item = PreviewItem(nodeId: nodeId, path: path)
        self.items = [item]
        self.currentIndex = 0
        loadCurrent(highlightLine: highlightLine, forceAsText: false, forceRefresh: false)
        populateSiblingsInBackground(for: item)
    }

    /// Updates selection seamlessly while the preview window is already open (e.g. arrowing in FileTable).
    public func followSelection(items newItems: [PreviewItem], selected: PreviewItem) {
        guard selected.id != currentItem?.id else { return }
        open(items: newItems, selected: selected, highlightLine: nil)
    }

    public func goPrevious() {
        guard canGoPrevious else { return }
        currentIndex -= 1
        loadCurrent(highlightLine: nil, forceAsText: false, forceRefresh: false)
    }

    public func goNext() {
        guard canGoNext else { return }
        currentIndex += 1
        loadCurrent(highlightLine: nil, forceAsText: false, forceRefresh: false)
    }

    public func toggleDocumentMode() {
        documentMode = (documentMode == .rendered) ? .source : .rendered
    }

    public func toggleMarkdownMode() {
        toggleDocumentMode()
    }

    public func triggerFind() {
        findTriggerToken &+= 1
    }

    public func reloadWebPreview() {
        webReloadToken &+= 1
    }

    public func materializeForShare() async throws -> URL {
        guard let item = currentItem else {
            throw NSError(
                domain: "NyaTerminal.Preview",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "No file selected to share."]
            )
        }
        guard !item.isDirectory else {
            throw NSError(
                domain: "NyaTerminal.Preview",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Folders cannot be shared directly."]
            )
        }
        isPreparingShare = true
        defer { isPreparingShare = false }
        return try await materializer.materialize(item.transferRef, trackTransfer: false)
    }

    public func forceViewAsText() {
        loadCurrent(highlightLine: nil, forceAsText: true, forceRefresh: false)
    }

    public func reloadCurrent() {
        _webController?.invalidateRenderCache()
        if let item = currentItem {
            materializer.invalidate(for: item.transferRef)
        }
        if isShowingRenderedWebDocument {
            webReloadToken &+= 1
        }
        loadCurrent(highlightLine: nil, forceAsText: false, forceRefresh: true)
    }

    public func cancelAll() {
        loadGeneration &+= 1
        loadTask?.cancel()
        siblingsTask?.cancel()
        linkProbeTask?.cancel()
        loadTask = nil
        siblingsTask = nil
        linkProbeTask = nil
        resolvedMediaMetadata = nil
        _webController?.stopAndClear()
        // Unload heavy image / PDF / AVPlayer / text buffers completely when closing preview.
        contentState = .idle
    }

    // MARK: - Unified Loading Pipeline

    private func loadCurrent(highlightLine: Int?, forceAsText: Bool, forceRefresh: Bool) {
        guard let item = currentItem else { return }
        loadGeneration &+= 1
        let gen = loadGeneration
        loadTask?.cancel()
        imageTransform.resetAll()
        resolvedMediaMetadata = nil

        if item.isDirectory {
            _webController?.stopAndClear()
            contentState = .folderInfo
            return
        }

        let category = forceAsText ? .plainText : item.category
        let willUseWebView = (category == .markdown || category == .html) && documentMode == .rendered
        if !willUseWebView {
            _webController?.stopAndClear()
        }

        // Fast path: already-cached image renders without a loading flash if not forcing refresh.
        if !forceRefresh, category == .image, let cached = materializer.cachedURL(for: item.transferRef) {
            contentState = .loading("Decoding \(item.name)…")
            loadTask = Task { [weak self] in
                await self?.finishImageLoad(url: cached, item: item, gen: gen)
            }
            prefetchAdjacentImages()
            return
        }

        contentState = .loading("Loading \(item.name)…")

        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                switch category {
                case .directory:
                    await MainActor.run {
                        guard self.loadGeneration == gen else { return }
                        self.contentState = .folderInfo
                    }

                case .image:
                    try await self.loadImage(item: item, gen: gen, forceRefresh: forceRefresh)

                case .markdown, .html, .code, .plainText:
                    try await self.loadText(item: item, highlightLine: highlightLine, forceAsText: forceAsText, gen: gen)

                case .video, .audio:
                    try await self.loadMedia(item: item, isAudioOnly: category == .audio, gen: gen, forceRefresh: forceRefresh)

                case .pdf:
                    try await self.loadPDF(item: item, gen: gen, forceRefresh: forceRefresh)

                case .archive, .binary:
                    try await self.loadBinaryOrSniffText(item: item, highlightLine: highlightLine, gen: gen)
                }
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run {
                    guard self.loadGeneration == gen else { return }
                    self.contentState = .error(error.localizedDescription)
                }
            }
        }
    }

    // MARK: - Type-Specific Loaders

    private func resolveVerifiedFileSize(for item: PreviewItem) async throws -> UInt64 {
        if item.size > 0 { return item.size }
        let probe = try await backend.readFileRange(nodeId: item.nodeId, path: item.path, offset: 0, length: 1)
        return probe.totalSize
    }

    private func loadImage(item: PreviewItem, gen: UInt64, forceRefresh: Bool) async throws {
        let verifiedSize = try await resolveVerifiedFileSize(for: item)
        try Task.checkCancellation()
        if verifiedSize > Self.maxImageBytes {
            let limit = FileMetadataFormatter.formatSize(Self.maxImageBytes, isDirectory: false)
            guard loadGeneration == gen else { return }
            contentState = .error("Image exceeds preview limit (\(limit))")
            return
        }
        let localURL = try await materializer.materialize(
            item.transferRef,
            trackTransfer: false,
            forceRefresh: forceRefresh
        )
        try Task.checkCancellation()
        await finishImageLoad(url: localURL, item: item, gen: gen)
        prefetchAdjacentImages()
    }

    private func finishImageLoad(url: URL, item: PreviewItem, gen: UInt64) async {
        let isSVG = FileClassification.isSVG(name: item.name)
        let sizeHint = item.size
        let ext = item.fileExtension
        let metadata = await Task.detached(priority: .userInitiated) {
            Self.extractImageMetadata(at: url, fallbackSize: sizeHint, fileExtension: ext, isSVG: isSVG)
        }.value

        guard !Task.isCancelled, loadGeneration == gen else { return }
        contentState = .image(ImagePreviewContent(localURL: url, isSVG: isSVG, metadata: metadata))
    }

    private nonisolated static func decodeTextAndCount(
        _ data: Data,
        trimIncompleteTrailingUTF8: Bool = false
    ) -> (text: String, lineCount: Int, characterCount: Int) {
        let decoded: String
        if let utf8 = String(data: data, encoding: .utf8) {
            decoded = utf8
        } else if trimIncompleteTrailingUTF8,
                  let trimmedUTF8 = decodeTruncatedUTF8(data) {
            decoded = trimmedUTF8
        } else if let latin1 = String(data: data, encoding: .isoLatin1) {
            decoded = latin1
        } else {
            decoded = String(decoding: data, as: UTF8.self)
        }
        let lineCount = data.isEmpty ? 0 : data.reduce(1) { $0 + ($1 == 0x0A ? 1 : 0) }
        return (decoded, lineCount, decoded.count)
    }

    internal nonisolated static func decodeTruncatedUTF8(_ data: Data) -> String? {
        guard data.count > 1 else { return nil }
        let maxTrim = min(3, data.count - 1)
        for trim in 1...maxTrim {
            let tailStart = data.index(data.endIndex, offsetBy: -trim)
            let lead = data[tailStart]
            // Only trim a genuine incomplete UTF-8 multi-byte tail (lead byte >= 0xC0 followed by
            // 0..2 continuation bytes 0x80...0xBF) so non-UTF-8 Latin-1 chunks aren't truncated.
            guard lead >= 0xC0 else { continue }
            var allContinuations = true
            var idx = data.index(after: tailStart)
            while idx < data.endIndex {
                if (data[idx] & 0xC0) != 0x80 {
                    allContinuations = false
                    break
                }
                idx = data.index(after: idx)
            }
            guard allContinuations else { continue }
            if let valid = String(data: data[..<tailStart], encoding: .utf8) {
                return valid
            }
        }
        return nil
    }

    private func loadText(item: PreviewItem, highlightLine: Int?, forceAsText: Bool, gen: UInt64) async throws {
        let res = try await backend.readFileRange(
            nodeId: item.nodeId,
            path: item.path,
            offset: 0,
            length: Self.initialTextChunkBytes
        )
        try Task.checkCancellation()

        let rawData = res.data
        let isTruncated = !res.eof
        let fileExt = item.fileExtension
        let (decoded, lineCount, charCount, formatted): (String, Int, Int, JSONPrettyFormatter.Result?)
        if rawData.count > 16_384 || fileExt == "json" {
            (decoded, lineCount, charCount, formatted) = await Task.detached(priority: .userInitiated) {
                let parsed = Self.decodeTextAndCount(rawData, trimIncompleteTrailingUTF8: isTruncated)
                let pretty = JSONPrettyFormatter.formatIfBeneficial(parsed.text, fileExtension: fileExt)
                return (parsed.text, parsed.lineCount, parsed.characterCount, pretty)
            }.value
        } else {
            let parsed = Self.decodeTextAndCount(rawData, trimIncompleteTrailingUTF8: isTruncated)
            decoded = parsed.text
            lineCount = parsed.lineCount
            charCount = parsed.characterCount
            formatted = nil
        }
        try Task.checkCancellation()

        let renderKind: DocumentRenderKind
        if forceAsText {
            renderKind = .plain
        } else if item.category == .markdown {
            renderKind = .markdown
        } else if item.category == .html {
            renderKind = .html
        } else {
            renderKind = .plain
        }

        let defaultToFormatted = (formatted?.isMinified == true) && (highlightLine == nil)
        let content = TextPreviewContent(
            text: decoded,
            fileExtension: fileExt,
            language: FileClassification.languageDisplayName(for: item.name),
            lineCount: lineCount,
            characterCount: charCount,
            totalSize: res.totalSize,
            isTruncated: isTruncated,
            renderKind: renderKind,
            highlightLine: highlightLine,
            formattedText: formatted?.formattedText,
            formattedLineCount: formatted?.lineCount,
            defaultToFormatted: defaultToFormatted
        )

        guard loadGeneration == gen else { return }
        // If jumping to a specific source line (e.g. terminal `README.md:42` or `index.html:12` link),
        // switch automatically to Source view so the target line is immediately highlighted!
        if highlightLine != nil && content.supportsRenderedMode {
            documentMode = .source
        }
        formatJSON = content.defaultToFormatted
        contentState = .text(content)
    }

    public func loadFullTextFile() {
        guard let item = currentItem, case .text(let current) = contentState, current.isTruncated else { return }
        guard current.totalSize <= Self.maxFullTextBytes else {
            let limit = FileMetadataFormatter.formatSize(Self.maxFullTextBytes, isDirectory: false)
            showToast("File exceeds \(limit) full-view limit — use Save As…")
            return
        }

        let gen = loadGeneration
        let highlight = current.highlightLine
        let fileExt = current.fileExtension
        let hadFormatterBefore = current.canFormatJSON
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let localURL = try await self.materializer.materialize(item.transferRef, trackTransfer: false)
                try Task.checkCancellation()
                let (decoded, lineCount, charCount, byteCount, formatted) = try await Task.detached(priority: .userInitiated) {
                    let data = try Data(contentsOf: localURL)
                    let parsed = Self.decodeTextAndCount(data, trimIncompleteTrailingUTF8: false)
                    let pretty = JSONPrettyFormatter.formatIfBeneficial(parsed.text, fileExtension: fileExt)
                    return (parsed.text, parsed.lineCount, parsed.characterCount, UInt64(data.count), pretty)
                }.value
                try Task.checkCancellation()
                guard self.loadGeneration == gen else { return }
                let defaultToFormatted = (formatted?.isMinified == true) && (highlight == nil)
                // Preserve user's explicit Raw/Formatted toggle (including toggles made during download)
                // when formatting was already available; only auto-enable if formatting newly became available.
                self.formatJSON = formatted != nil
                    ? (hadFormatterBefore ? self.formatJSON : defaultToFormatted)
                    : false
                self.contentState = .text(TextPreviewContent(
                    text: decoded,
                    fileExtension: current.fileExtension,
                    language: current.language,
                    lineCount: lineCount,
                    characterCount: charCount,
                    totalSize: byteCount,
                    isTruncated: false,
                    renderKind: current.renderKind,
                    highlightLine: highlight,
                    formattedText: formatted?.formattedText,
                    formattedLineCount: formatted?.lineCount,
                    defaultToFormatted: defaultToFormatted
                ))
            } catch is CancellationError {
                return
            } catch {
                guard self.loadGeneration == gen else { return }
                self.showToast("Failed to load full file: \(error.localizedDescription)")
            }
        }
    }

    private func loadMedia(item: PreviewItem, isAudioOnly: Bool, gen: UInt64, forceRefresh: Bool) async throws {
        // 1. Local file or already-materialized cache hit -> direct zero-latency local playback!
        if !forceRefresh, let cached = materializer.cachedURL(for: item.transferRef) {
            guard loadGeneration == gen else { return }
            contentState = .media(MediaPreviewContent(
                source: .localFile(cached),
                isAudioOnly: isAudioOnly,
                metadata: nil
            ))
            return
        }

        // 2. Small remote media -> materialize to cache once for ultra-smooth playback & instant copy hit.
        if item.size > 0 && item.size <= Self.smallMediaDownloadThreshold {
            let localURL = try await materializer.materialize(
                item.transferRef,
                trackTransfer: false,
                forceRefresh: forceRefresh
            )
            try Task.checkCancellation()
            guard loadGeneration == gen else { return }
            contentState = .media(MediaPreviewContent(
                source: .localFile(localURL),
                isAudioOnly: isAudioOnly,
                metadata: nil
            ))
            return
        }

        // 3. Large remote media -> stream on demand via RemoteAVAssetResourceLoader (byte-range RPC)!
        var totalSize = item.size
        if totalSize == 0 {
            if let probe = try? await backend.readFileRange(nodeId: item.nodeId, path: item.path, offset: 0, length: 1) {
                totalSize = probe.totalSize
            }
        }
        try Task.checkCancellation()
        guard loadGeneration == gen else { return }
        contentState = .media(MediaPreviewContent(
            source: .remoteStream(
                nodeId: item.nodeId,
                path: item.path,
                fileName: item.name,
                totalSize: totalSize
            ),
            isAudioOnly: isAudioOnly,
            metadata: nil
        ))
    }

    private func loadPDF(item: PreviewItem, gen: UInt64, forceRefresh: Bool) async throws {
        let verifiedSize = try await resolveVerifiedFileSize(for: item)
        try Task.checkCancellation()
        if verifiedSize > Self.maxPDFBytes {
            let limit = FileMetadataFormatter.formatSize(Self.maxPDFBytes, isDirectory: false)
            guard loadGeneration == gen else { return }
            contentState = .error("PDF exceeds preview limit (\(limit))")
            return
        }
        let localURL = try await materializer.materialize(
            item.transferRef,
            trackTransfer: false,
            forceRefresh: forceRefresh
        )
        try Task.checkCancellation()
        // Parse `PDFDocument` ONCE off the main thread and hand the boxed document to `PDFPreviewPane`.
        let parsed: (pageCount: Int, isLocked: Bool, box: SendablePDFDocumentBox?) = await Task.detached(priority: .userInitiated) {
            guard let doc = PDFDocument(url: localURL) else {
                return (0, false, nil)
            }
            return (doc.pageCount, doc.isLocked, SendablePDFDocumentBox(doc))
        }.value
        try Task.checkCancellation()
        guard loadGeneration == gen else { return }
        contentState = .pdf(PDFPreviewContent(
            localURL: localURL,
            pageCount: parsed.pageCount,
            isLocked: parsed.isLocked,
            documentBox: parsed.box
        ))
    }

    private func loadBinaryOrSniffText(item: PreviewItem, highlightLine: Int?, gen: UInt64) async throws {
        // Read first 8 KB to sniff whether an extensionless/unknown file is actually UTF-8 text.
        let probe = try await backend.readFileRange(nodeId: item.nodeId, path: item.path, offset: 0, length: 8192)
        try Task.checkCancellation()

        let looksLikeText = item.category != .archive && FileClassification.detectTextContent(probe.data)
        if looksLikeText || highlightLine != nil {
            if probe.eof {
                let decoded = String(data: probe.data, encoding: .utf8) ?? String(decoding: probe.data, as: UTF8.self)
                let lineCount = decoded.isEmpty ? 0 : decoded.reduce(1) { $0 + ($1 == "\n" ? 1 : 0) }
                guard loadGeneration == gen else { return }
                formatJSON = false
                contentState = .text(TextPreviewContent(
                    text: decoded,
                    fileExtension: item.fileExtension,
                    language: FileClassification.languageDisplayName(for: item.name),
                    lineCount: lineCount,
                    characterCount: decoded.count,
                    totalSize: probe.totalSize,
                    isTruncated: false,
                    renderKind: .plain,
                    highlightLine: highlightLine
                ))
            } else {
                try await loadText(item: item, highlightLine: highlightLine, forceAsText: true, gen: gen)
            }
            return
        }

        guard loadGeneration == gen else { return }
        contentState = .binary(BinaryPreviewContent(
            sampleBytes: Data(probe.data.prefix(4096)),
            totalSize: probe.totalSize,
            canTryText: !probe.data.isEmpty
        ))
    }

    // MARK: - Background Sibling Discovery & Adjacent Image Prefetch

    private func populateSiblingsInBackground(for item: PreviewItem) {
        siblingsTask?.cancel()
        let parent = item.parentDirectory
        let nid = item.nodeId
        let targetPath = item.path
        let backendRef = backend

        siblingsTask = Task { [weak self] in
            guard let res = try? await backendRef.listDir(nodeId: nid, path: parent),
                  !Task.isCancelled
            else { return }

            let now = Date()
            let files = res.entries
                .filter { $0.kind != "directory" }
                .map { PreviewItem(nodeId: nid, row: FileRowItem(entry: $0, referenceNow: now)) }

            await MainActor.run { [weak self] in
                guard let self, self.currentItem?.path == targetPath, self.currentItem?.nodeId == nid else { return }
                if let idx = files.firstIndex(where: { $0.path == targetPath }) {
                    self.items = files
                    self.currentIndex = idx
                    self.prefetchAdjacentImages()
                }
            }
        }
    }

    private func prefetchAdjacentImages() {
        for delta in [1, -1] {
            let idx = currentIndex + delta
            guard items.indices.contains(idx) else { continue }
            let candidate = items[idx]
            if candidate.category == .image,
               candidate.size <= Self.imagePrefetchLimitBytes {
                materializer.prefetch(candidate.transferRef, trackTransfer: false)
            }
        }
    }

    // MARK: - Image Metadata Extraction (Off Main Thread)

    nonisolated static func extractImageMetadata(
        at url: URL,
        fallbackSize: UInt64,
        fileExtension: String,
        isSVG: Bool
    ) -> ImageMetadata {
        let actualSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? fallbackSize
        let fmtUpper = fileExtension.isEmpty ? "Image" : fileExtension.uppercased()

        if isSVG {
            return ImageMetadata(
                pixelWidth: 0,
                pixelHeight: 0,
                dpiWidth: nil,
                colorModel: "Vector (SVG)",
                colorProfile: nil,
                bitDepth: nil,
                hasAlpha: true,
                formatName: "SVG",
                frameCount: 1,
                fileSize: actualSize,
                exifFields: []
            )
        }

        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return ImageMetadata(
                pixelWidth: 0,
                pixelHeight: 0,
                dpiWidth: nil,
                colorModel: nil,
                colorProfile: nil,
                bitDepth: nil,
                hasAlpha: false,
                formatName: fmtUpper,
                frameCount: 1,
                fileSize: actualSize,
                exifFields: []
            )
        }

        let frameCount = max(1, CGImageSourceGetCount(source))
        let props = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]) ?? [:]
        let rawWidth = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let rawHeight = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        // EXIF orientations 5..8 rotate 90°/270° — swap width & height so portrait photos never stretch!
        let swapped = (orientation >= 5 && orientation <= 8)
        let width = swapped ? rawHeight : rawWidth
        let height = swapped ? rawWidth : rawHeight
        let dpi = (props[kCGImagePropertyDPIWidth] as? NSNumber)?.intValue
        let colorModel = props[kCGImagePropertyColorModel] as? String
        let profile = props[kCGImagePropertyProfileName] as? String
        let depth = (props[kCGImagePropertyDepth] as? NSNumber)?.intValue
        let hasAlpha = (props[kCGImagePropertyHasAlpha] as? Bool) ?? false

        var exifFields: [(String, String)] = []
        if let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            let make = (tiff[kCGImagePropertyTIFFMake] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let model = (tiff[kCGImagePropertyTIFFModel] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let model, !model.isEmpty {
                let camera = (make != nil && !model.lowercased().hasPrefix(make!.lowercased()))
                    ? "\(make!) \(model)" : model
                exifFields.append(("Camera", camera))
            }
        }
        if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            if let lens = exif[kCGImagePropertyExifLensModel] as? String, !lens.isEmpty {
                exifFields.append(("Lens", lens))
            }
            if let fNum = exif[kCGImagePropertyExifFNumber] as? Double {
                exifFields.append(("Aperture", String(format: "ƒ/%.1f", fNum)))
            }
            if let exp = exif[kCGImagePropertyExifExposureTime] as? Double, exp > 0 {
                let text = exp < 1 ? "1/\(Int((1.0 / exp).rounded()))s" : String(format: "%.1fs", exp)
                exifFields.append(("Shutter", text))
            }
            if let isoArr = exif[kCGImagePropertyExifISOSpeedRatings] as? [Int], let iso = isoArr.first {
                exifFields.append(("ISO", "\(iso)"))
            }
            if let dateStr = exif[kCGImagePropertyExifDateTimeOriginal] as? String, !dateStr.isEmpty {
                exifFields.append(("Captured", dateStr))
            }
        }

        return ImageMetadata(
            pixelWidth: width,
            pixelHeight: height,
            dpiWidth: dpi,
            colorModel: colorModel,
            colorProfile: profile,
            bitDepth: depth,
            hasAlpha: hasAlpha,
            formatName: fmtUpper,
            frameCount: frameCount,
            fileSize: actualSize,
            exifFields: exifFields
        )
    }

    // MARK: - Actions (Unified with NyaCore Clipboard & Transfer Services)

    public func copyCurrentFile() {
        guard let item = currentItem else { return }
        #if canImport(AppKit)
        clipboardService.copyFiles([item.transferRef])
        showToast("Copied \(item.name)")
        #elseif canImport(UIKit)
        switch contentState {
        case .image(let img) where !img.isSVG:
            if let uiImg = UIImage(contentsOfFile: img.localURL.path) {
                UIPasteboard.general.image = uiImg
                showToast("Copied image")
                return
            }
            copyCurrentPath()
        case .text(let txt):
            clipboardService.copyText(txt.displayedText(formatted: formatJSON))
            showToast("Copied text")
        default:
            copyCurrentPath()
        }
        #else
        copyCurrentPath()
        #endif
    }

    public func copyCurrentPath() {
        guard let item = currentItem else { return }
        clipboardService.copyPaths([item.path])
        showToast("Copied path")
    }

    public func copyCurrentTextContent() {
        if case .text(let content) = contentState {
            clipboardService.copyText(content.displayedText(formatted: formatJSON))
            showToast("Copied text")
        }
    }

    /// Opens a relative file or directory link clicked inside Markdown or HTML preview.
    public func openRelativeLink(nodeId: String, remotePath: String) {
        linkProbeTask?.cancel()
        let gen = loadGeneration
        let backendRef = backend
        linkProbeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let fileRead = try? await backendRef.readFileRange(nodeId: nodeId, path: remotePath, offset: 0, length: 1)
            guard !Task.isCancelled, self.loadGeneration == gen else { return }
            if fileRead == nil,
               let dirRes = try? await backendRef.listDir(nodeId: nodeId, path: remotePath),
               !Task.isCancelled,
               self.loadGeneration == gen,
               dirRes.exists,
               let onOpenDirectory = self.onOpenDirectory {
                onOpenDirectory(nodeId, dirRes.resolvedPath)
                return
            }
            guard !Task.isCancelled, self.loadGeneration == gen else { return }
            self.openPath(nodeId: nodeId, path: remotePath)
        }
    }

    private func copyRemoteImageToPasteboard(nodeId: String, remotePath: String) {
        let name = PreviewItem.lexicalLastPathComponent(of: remotePath)
        let ref = FileTransferRef(nodeId: nodeId, path: remotePath, name: name.isEmpty ? "image" : name, isDirectory: false)
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let localURL = try await self.materializer.materialize(ref, trackTransfer: false)
                #if canImport(AppKit)
                if FileClassification.isSVG(name: name), let svg = try? String(contentsOf: localURL, encoding: .utf8) {
                    self.clipboardService.copyText(svg)
                    self.showToast("Copied SVG")
                } else if let img = NSImage(contentsOf: localURL) {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.writeObjects([img])
                    self.showToast("Copied image")
                } else {
                    self.clipboardService.copyFiles([ref])
                    self.showToast("Copied \(name)")
                }
                #elseif canImport(UIKit)
                if FileClassification.isSVG(name: name), let svg = try? String(contentsOf: localURL, encoding: .utf8) {
                    self.clipboardService.copyText(svg)
                    self.showToast("Copied SVG")
                } else if let img = UIImage(contentsOfFile: localURL.path) {
                    UIPasteboard.general.image = img
                    self.showToast("Copied image")
                } else {
                    self.clipboardService.copyPaths([remotePath])
                    self.showToast("Copied path")
                }
                #endif
            } catch {
                self.showToast("Failed to copy image")
            }
        }
    }

    public func showToast(_ message: String) {
        toastMessage = message
        toastTask?.cancel()
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            if !Task.isCancelled, self?.toastMessage == message {
                self?.toastMessage = nil
            }
        }
    }
}
