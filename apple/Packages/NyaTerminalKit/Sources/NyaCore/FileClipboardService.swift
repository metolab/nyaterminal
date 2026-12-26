import Foundation
import ImageIO
import os
import UniformTypeIdentifiers

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

#if canImport(AppKit)
public enum NyaPasteboardType {
    /// Eagerly serialized JSON `[FileTransferRef]` enabling zero-download in-app paste/drag
    /// (File Manager ↔ Terminal and cross-host file transfer) while external apps receive lazy `.fileURL`!
    public static let fileRefs = NSPasteboard.PasteboardType("moe.lyn.nyaterminal.v2.file-refs")
}
#endif

/// Zero-prompt summary of pasteable files/images present on an iOS pasteboard (also unit-testable on macOS).
public struct IOSPasteboardInspection: Sendable, Equatable {
    public let itemCount: Int
    public let hasFilesOrImages: Bool
    public let isAllImages: Bool
    /// True when the clipboard holds files/images that should take priority over plain-text terminal paste
    /// (e.g. `public.file-url`, non-text file UTTypes, or images without accompanying plain text).
    public let shouldInterceptTerminalPaste: Bool

    public init(
        itemCount: Int,
        hasFilesOrImages: Bool,
        isAllImages: Bool,
        shouldInterceptTerminalPaste: Bool
    ) {
        self.itemCount = itemCount
        self.hasFilesOrImages = hasFilesOrImages
        self.isAllImages = isAllImages
        self.shouldInterceptTerminalPaste = shouldInterceptTerminalPaste
    }

    public var pasteActionTitle: String {
        guard hasFilesOrImages else { return "Paste" }
        if isAllImages {
            return itemCount <= 1 ? "Paste Image" : "Paste \(itemCount) Images"
        }
        return itemCount <= 1 ? "Paste File" : "Paste \(itemCount) Files"
    }
}

/// Pure UTI classification for clipboard items (shared between iOS runtime and cross-platform unit tests).
public enum ClipboardItemClassification: Sendable, Equatable {
    case none
    case fileURL
    case file(UTType?)
    case image
    case imageWithPlainText
}

/// Unified clipboard & drag-and-drop infrastructure shared between File Manager, Unified Preview, and Terminal.
///
/// Key capabilities:
/// - **macOS**:
///   - Copying remote files (`⌘C`) writes `NyaPasteboardType.fileRefs` eagerly AND attaches a lazy
///     `NSPasteboardItemDataProvider` for `.fileURL` (plus `.png` for single images) with zero eager download.
///   - Pasting or dragging supports multiple NyaTerminal file refs, multiple Finder files/folders,
///     multiple raw clipboard images (PNG/JPEG/GIF/WebP/SVG/TIFF/HEIC/BMP), mixed items, and
///     macOS drag file promises (`NSFilePromiseReceiver`, e.g. dragging multiple photos from Photos.app).
/// - **iOS**:
///   - Zero-prompt pasteboard inspection via `types(forItemSet:)` / `hasImages` / `hasStrings`.
///   - Multi-item async loading via `NSItemProvider` supporting multiple photos from Photos, videos,
///     multiple files/folders from Files app, screenshots, and mixed pasteboards while preserving order
///     and original filenames/formats.
public final class FileClipboardService: @unchecked Sendable {
    public let materializer: FileMaterializer
    public let prewarmLimitBytes: UInt64

    public static let defaultPrewarmLimitBytes: UInt64 = 4 * 1024 * 1024

    #if canImport(AppKit)
    private let providersLock = OSAllocatedUnfairLock<[ObjectIdentifier: LazyRemoteFileDataProvider]>(
        initialState: [:]
    )

    private static let promiseQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "moe.lyn.nyaterminal.v2.file-promise-in"
        q.maxConcurrentOperationCount = 4
        q.qualityOfService = .userInitiated
        return q
    }()
    #endif

    /// Image UTTypes whose raw bytes are universally supported across macOS/Linux/AI tools without transcoding.
    public static let passthroughImageTypes: [(type: UTType, fileExtension: String)] = [
        (.png, "png"),
        (.jpeg, "jpg"),
        (.gif, "gif"),
        (.webP, "webp"),
        (.svg, "svg"),
    ]

    /// Image UTTypes transcoded to PNG when read as raw clipboard bytes for broad remote compatibility.
    public static let transcodeImageTypes: [UTType] = [
        .heic,
        .heif,
        .tiff,
        .bmp,
        .ico,
        .icns,
        .image,
    ]

    private static let fileProviderMarkerIdentifiers: Set<String> = [
        UTType.fileURL.identifier,
        "com.apple.FileProvider.item",
        "com.apple.uikit.file-provider-item",
        "com.apple.DocumentManager.file",
    ]

    private static let plainTextIdentifiers: Set<String> = [
        UTType.utf8PlainText.identifier,
        UTType.plainText.identifier,
        UTType.utf16PlainText.identifier,
        UTType.utf16ExternalPlainText.identifier,
        UTType.text.identifier,
        UTType.rtf.identifier,
        UTType.rtfd.identifier,
        UTType.flatRTFD.identifier,
        UTType.html.identifier,
    ]

    private static let ignoredBookkeepingIdentifiers: Set<String> = [
        UTType.webArchive.identifier,
        "Apple Web Archive pasteboard type",
        "com.apple.uikit.attributedstring",
        "com.apple.uikit.color",
        "com.apple.property-list",
        "com.apple.xml-property-list",
        "com.apple.binary-property-list",
        UTType.url.identifier,
        "public.url-name",
        "com.apple.notes.richtext",
        "com.apple.MobileSMS.text",
        "com.apple.is-remote-clipboard",
    ]

    public init(
        materializer: FileMaterializer,
        prewarmLimitBytes: UInt64 = FileClipboardService.defaultPrewarmLimitBytes
    ) {
        self.materializer = materializer
        self.prewarmLimitBytes = prewarmLimitBytes
    }

    // MARK: - Shared UTI Classification (Cross-Platform)

    /// Classifies one pasteboard item's UTI list without reading any pasteboard data.
    public static func classifyItemTypes(_ identifiers: [String]) -> ClipboardItemClassification {
        guard !identifiers.isEmpty else { return .none }

        // 1. Explicit file URL / FileProvider markers ALWAYS win over accompanying filename text.
        if identifiers.contains(where: { fileProviderMarkerIdentifiers.contains($0) }) {
            return .fileURL
        }

        let resolvedTypes = identifiers.compactMap(UTType.init)

        let hasPlainText = identifiers.contains(where: { plainTextIdentifiers.contains($0) })
            || resolvedTypes.contains(where: { type in
                !type.isDynamic
                    && (type == .plainText || type == .utf8PlainText || type == .rtf || type == .rtfd || type == .flatRTFD || type == .html)
            })

        // 2. Image types (including UIKit's UIImage representation).
        let hasImage = identifiers.contains("com.apple.uikit.image")
            || resolvedTypes.contains(where: { !$0.isDynamic && $0.conforms(to: .image) })
        if hasImage {
            return hasPlainText ? .imageWithPlainText : .image
        }

        // 3. Folders / directories (excluding RTFD packages which are rich text).
        if let folderType = resolvedTypes.first(where: { type in
            !type.isDynamic
                && (type.conforms(to: .folder) || type.conforms(to: .directory))
                && !type.conforms(to: .rtfd)
                && !type.conforms(to: .flatRTFD)
        }) {
            return .file(folderType)
        }

        // 4. Plain text / rich text selections (without file URL) must NOT be hijacked as data files.
        if hasPlainText {
            return .none
        }

        // 5. Concrete non-text file / media / document / archive / source-code / data UTTypes.
        if let concreteFileType = preferredConcreteFileType(among: identifiers) {
            return .file(concreteFileType)
        }

        return .none
    }

    /// Selects the most specific concrete file UTType among `identifiers` (ignoring URLs, plain text
    /// bookkeeping, and dynamic pasteboard markers unless needed).
    public static func preferredConcreteFileType(among identifiers: [String]) -> UTType? {
        let candidates = identifiers.compactMap(UTType.init).filter { type in
            !type.isDynamic
                && !fileProviderMarkerIdentifiers.contains(type.identifier)
                && !ignoredBookkeepingIdentifiers.contains(type.identifier)
                && !type.conforms(to: .url)
                && !type.conforms(to: .propertyList)
                && !type.conforms(to: .rtfd)
                && !type.conforms(to: .flatRTFD)
                && (type.conforms(to: .data) || type.conforms(to: .folder) || type.conforms(to: .directory))
        }
        guard !candidates.isEmpty else { return nil }
        // Prefer specific file types (e.g. pdf, zip, mpeg4, swift-source, json) over generic `.data` / `.item` / `.content`.
        let generic: Set<UTType> = [.data, .item, .content, .compositeContent]
        if let specific = candidates.first(where: { !generic.contains($0) }) {
            return specific
        }
        return candidates.first
    }

    /// Inspects an array of per-item UTI lists (as returned by `UIPasteboard.types(forItemSet: nil)`)
    /// without reading any pasteboard content.
    public static func inspectItemTypes(
        _ itemTypeSets: [[String]],
        hasImages: Bool = false,
        hasStrings: Bool = false
    ) -> IOSPasteboardInspection {
        var fileURLCount = 0
        var fileCount = 0
        var imageCount = 0
        var imageWithPlainTextCount = 0

        for typeSet in itemTypeSets {
            switch classifyItemTypes(typeSet) {
            case .none:
                break
            case .fileURL:
                fileURLCount += 1
            case .file:
                fileCount += 1
            case .image:
                imageCount += 1
            case .imageWithPlainText:
                imageWithPlainTextCount += 1
            }
        }

        // Fallback when pasteboard reports `hasImages` without explicit item type arrays.
        if itemTypeSets.isEmpty && hasImages {
            if hasStrings {
                imageWithPlainTextCount = 1
            } else {
                imageCount = 1
            }
        }

        let strictCount = fileURLCount + fileCount + imageCount
        let totalCount = strictCount + imageWithPlainTextCount
        let hasFilesOrImages = totalCount > 0
        let shouldIntercept = strictCount > 0
        let isAllImages = totalCount > 0 && fileURLCount == 0 && fileCount == 0
        let effectiveCount = shouldIntercept ? strictCount : totalCount

        return IOSPasteboardInspection(
            itemCount: effectiveCount,
            hasFilesOrImages: hasFilesOrImages,
            isAllImages: isAllImages,
            shouldInterceptTerminalPaste: shouldIntercept
        )
    }

    // MARK: - Copy & Paste Helpers (macOS)

    #if canImport(AppKit)
    public static let supportedImagePasteboardTypes: [NSPasteboard.PasteboardType] = [
        .png,
        NSPasteboard.PasteboardType(UTType.jpeg.identifier),
        NSPasteboard.PasteboardType(UTType.gif.identifier),
        NSPasteboard.PasteboardType(UTType.webP.identifier),
        NSPasteboard.PasteboardType(UTType.svg.identifier),
        NSPasteboard.PasteboardType(UTType.heic.identifier),
        NSPasteboard.PasteboardType(UTType.heif.identifier),
        .tiff,
        NSPasteboard.PasteboardType(UTType.bmp.identifier),
    ]

    public static var supportedDragTypes: [NSPasteboard.PasteboardType] {
        var types: [NSPasteboard.PasteboardType] = [NyaPasteboardType.fileRefs, .fileURL]
        types.append(contentsOf: supportedImagePasteboardTypes)
        types.append(contentsOf: NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType(rawValue: $0) })
        return types
    }

    /// Copies one or more local/remote files (or folders) onto the pasteboard so they can be pasted directly
    /// in Finder / system apps (with lazy on-demand download for remote items) AND inside NyaTerminal!
    @MainActor
    public func copyFiles(_ refs: [FileTransferRef], to pasteboard: NSPasteboard = .general) {
        guard !refs.isEmpty else { return }
        pasteboard.clearContents()

        let encoder = JSONEncoder()
        let isSingleImage = refs.count == 1 && refs[0].category == .image && !FileClassification.isSVG(name: refs[0].name)
        var pbItems: [NSPasteboardItem] = []

        for (idx, ref) in refs.enumerated() {
            let item = NSPasteboardItem()

            // Store the entire ref batch on item 0 so internal NyaTerminal paste
            // reads all copied files eagerly without triggering remote downloads.
            if idx == 0, let refsData = try? encoder.encode(refs) {
                item.setData(refsData, forType: NyaPasteboardType.fileRefs)
            }

            let siblingRefs = refs.count > 1 ? Array(refs.dropFirst(idx + 1)) : []
            let provider = LazyRemoteFileDataProvider(
                ref: ref,
                siblingPrefetchRefs: siblingRefs,
                materializer: materializer
            ) { [weak self] finished in
                self?.releaseProvider(finished)
            }
            retainProvider(provider)

            var providedTypes: [NSPasteboard.PasteboardType] = [.fileURL]
            if isSingleImage {
                providedTypes.append(.png)
            }
            item.setDataProvider(provider, forTypes: providedTypes)

            pbItems.append(item)
        }

        pasteboard.writeObjects(pbItems)

        // Opportunistically prewarm small regular files off the main thread so pasting in Finder
        // hits the local cache immediately without stalling AppKit's synchronous pasteboard callback.
        if prewarmLimitBytes > 0 {
            var prewarmedBytes: UInt64 = 0
            for ref in refs where !ref.isDirectory && ref.size > 0 && ref.size <= prewarmLimitBytes {
                if prewarmedBytes + ref.size > prewarmLimitBytes * 2 { break }
                prewarmedBytes += ref.size
                materializer.prefetch(ref, trackTransfer: false)
            }
        }
    }

    @MainActor
    public func copyPaths(_ paths: [String], to pasteboard: NSPasteboard = .general) {
        guard !paths.isEmpty else { return }
        copyText(paths.joined(separator: "\n"), to: pasteboard)
    }

    @MainActor
    public func copyText(_ text: String, to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// Lightweight O(1) check of whether the pasteboard holds pasteable files, file promises, or image data.
    /// ONLY inspects `pasteboard.types` — NEVER triggers lazy `NSPasteboardItemDataProvider` downloads!
    @MainActor
    public func hasPasteableFileOrImage(in pasteboard: NSPasteboard = .general) -> Bool {
        guard let types = pasteboard.types else { return false }
        if types.contains(NyaPasteboardType.fileRefs) { return true }
        if types.contains(.fileURL) { return true }
        for imgType in Self.supportedImagePasteboardTypes where types.contains(imgType) {
            return true
        }
        let promiseTypes = NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType(rawValue: $0) }
        for pType in promiseTypes where types.contains(pType) {
            return true
        }
        return false
    }

    /// Reads files, NyaTerminal file refs, or one-or-more raw images from any `NSPasteboard`
    /// (general clipboard OR drag pasteboard), preserving original multi-item order.
    ///
    /// Precedence:
    /// 1. `NyaPasteboardType.fileRefs` (zero download for internal NyaTerminal file copy/drag!)
    /// 2. Per-item walk across `pasteboard.pasteboardItems` extracting `.fileURL` and raw images
    ///    (PNG/JPEG/GIF/WebP/SVG/TIFF/HEIC/HEIF/BMP), supporting multi-file, multi-image, and mixed batches.
    /// 3. Legacy fallbacks (`readObjects(forClasses: [NSURL.self])` and `readObjects(forClasses: [NSImage.self])`).
    @MainActor
    public func readPayload(
        from pasteboard: NSPasteboard = .general,
        allowImageWhenPlainTextPresent: Bool = true
    ) -> ClipboardFilePayload? {
        // 1. Check NyaTerminal's eager internal file refs FIRST (never triggers lazy download!).
        if let items = pasteboard.pasteboardItems {
            let decoder = JSONDecoder()
            var collected: [FileTransferRef] = []
            for item in items {
                if let data = item.data(forType: NyaPasteboardType.fileRefs),
                   let decoded = try? decoder.decode([FileTransferRef].self, from: data) {
                    collected.append(contentsOf: decoded)
                }
            }
            if !collected.isEmpty {
                return .nyaFiles(collected)
            }
        }

        let hasPlainText = !(pasteboard.string(forType: .string)?.isEmpty ?? true)
        let allowRawImages = allowImageWhenPlainTextPresent || !hasPlainText

        // 2. Walk every NSPasteboardItem in order to support multiple files, multiple images, and mixed batches.
        if let items = pasteboard.pasteboardItems, !items.isEmpty {
            let multiItem = items.count > 1
            var parts: [ClipboardFilePayload] = []

            for (idx, item) in items.enumerated() {
                if let fileURL = Self.extractFileURL(from: item) {
                    parts.append(.localURLs([fileURL]))
                } else if allowRawImages,
                          let imageItem = Self.extractImageItem(from: item, batchIndex: multiItem ? idx + 1 : nil) {
                    parts.append(.dataItems([imageItem]))
                }
            }

            if let combined = ClipboardFilePayload.combining(parts) {
                return combined
            }
        }

        // 3. Fallback: standard local file URLs (covers legacy NSFilenamesPboardType).
        if let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty {
            return .localURLs(urls)
        }

        // 4. Fallback: multi-image NSImage objects on pasteboard.
        if allowRawImages,
           let images = pasteboard.readObjects(forClasses: [NSImage.self]) as? [NSImage],
           !images.isEmpty {
            let multi = images.count > 1
            var items: [ClipboardDataItem] = []
            for (idx, image) in images.enumerated() {
                if let png = Self.pngData(from: image) {
                    items.append(ClipboardDataItem(
                        data: png,
                        fileName: Self.timestampedImageName(index: multi ? idx + 1 : nil),
                        isImage: true
                    ))
                }
            }
            if !items.isEmpty {
                return .dataItems(items)
            }
        }

        return nil
    }

    /// Reads drag-and-drop `NSFilePromiseReceiver` items (e.g. dragging multiple photos out of macOS Photos.app).
    /// Call ONLY after synchronous `readPayload(from:)` returns `nil` so internal refs & `.fileURL` win first.
    @MainActor
    public func readFilePromises(from pasteboard: NSPasteboard) -> [NSFilePromiseReceiver] {
        (pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver]) ?? []
    }

    /// Asynchronously receives all promised files into a temporary staging directory, returning a
    /// `.localURLs` payload that automatically cleans up the staging directory once uploaded.
    /// Must be initiated on `@MainActor` so AppKit's `NSFilePromiseReceiver` starts on the main thread.
    @MainActor
    public func receiveFilePromises(
        _ receivers: [NSFilePromiseReceiver],
        timeoutSeconds: TimeInterval = 60
    ) async -> ClipboardFilePayload? {
        guard !receivers.isEmpty else { return nil }
        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nyaterminal-promise-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        } catch {
            return nil
        }

        let ordered = OrderedSlotStore<[URL]>(count: receivers.count)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumed = OSAllocatedUnfairLock<Bool>(initialState: false)
            let finishOnce: @Sendable () -> Void = {
                let shouldResume = resumed.withLock { already -> Bool in
                    if already { return false }
                    already = true
                    return true
                }
                if shouldResume {
                    continuation.resume()
                }
            }

            let group = DispatchGroup()
            for (idx, receiver) in receivers.enumerated() {
                let expectedCount = max(receiver.fileNames.count, 1)
                let collector = OSAllocatedUnfairLock<(urls: [URL], remaining: Int)>(
                    initialState: ([], expectedCount)
                )
                group.enter()
                receiver.receivePromisedFiles(
                    atDestination: stagingDir,
                    options: [:],
                    operationQueue: Self.promiseQueue
                ) { url, error in
                    let done = collector.withLock { st -> Bool in
                        if error == nil {
                            st.urls.append(url)
                        }
                        st.remaining -= 1
                        if st.remaining == 0 {
                            if !st.urls.isEmpty {
                                ordered.set(st.urls, at: idx)
                            }
                            return true
                        }
                        return false
                    }
                    if done {
                        group.leave()
                    }
                }
            }
            group.notify(queue: .global(qos: .userInitiated)) {
                finishOnce()
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds) {
                finishOnce()
            }
        }

        let urls = ordered.resolved().flatMap { $0 }
        guard !urls.isEmpty else {
            try? FileManager.default.removeItem(at: stagingDir)
            return nil
        }
        return .localURLs(urls, cleanupDirectories: [stagingDir])
    }

    private static func extractFileURL(from item: NSPasteboardItem) -> URL? {
        guard item.types.contains(.fileURL) else { return nil }
        var rawURL: URL?
        if let str = item.string(forType: .fileURL), !str.isEmpty {
            rawURL = URL(string: str)
        }
        if rawURL == nil, let data = item.data(forType: .fileURL), !data.isEmpty {
            rawURL = URL(dataRepresentation: data, relativeTo: nil)
        }
        guard let url = rawURL, url.isFileURL else { return nil }
        // Resolve macOS file-reference URLs (`file:///.file/id=...`) to real POSIX paths.
        return (url as NSURL).filePathURL ?? url
    }

    private static func extractImageItem(from item: NSPasteboardItem, batchIndex: Int?) -> ClipboardDataItem? {
        let available = Set(item.types)

        // 1. Passthrough universally supported formats with zero re-encoding.
        for entry in passthroughImageTypes {
            let pbType = NSPasteboard.PasteboardType(entry.type.identifier)
            if available.contains(pbType), let data = item.data(forType: pbType), !data.isEmpty {
                return ClipboardDataItem(
                    data: data,
                    fileName: timestampedImageName(fileExtension: entry.fileExtension, index: batchIndex),
                    isImage: true
                )
            }
        }

        // 2. Transcode TIFF / HEIC / HEIF / BMP to PNG for universal Linux/AI compatibility.
        let transcodeTypes: [NSPasteboard.PasteboardType] = [
            .tiff,
            NSPasteboard.PasteboardType(UTType.heic.identifier),
            NSPasteboard.PasteboardType(UTType.heif.identifier),
            NSPasteboard.PasteboardType(UTType.bmp.identifier),
        ]
        for pbType in transcodeTypes {
            if available.contains(pbType),
               let raw = item.data(forType: pbType),
               !raw.isEmpty,
               let png = pngData(fromEncodedImageData: raw) {
                return ClipboardDataItem(
                    data: png,
                    fileName: timestampedImageName(fileExtension: "png", index: batchIndex),
                    isImage: true
                )
            }
        }

        return nil
    }

    private static func pngData(from image: NSImage) -> Data? {
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff)
        else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    private static func pngData(fromEncodedImageData data: Data) -> Data? {
        if let rep = NSBitmapImageRep(data: data),
           let png = rep.representation(using: .png, properties: [:]) {
            return png
        }
        if let src = CGImageSourceCreateWithData(data as CFData, nil),
           let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            let out = NSMutableData()
            if let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(dest, cgImage, nil)
                if CGImageDestinationFinalize(dest), out.length > 0 {
                    return out as Data
                }
            }
        }
        if let img = NSImage(data: data) {
            return pngData(from: img)
        }
        return nil
    }

    /// Creates a native AppKit drag writer supporting BOTH:
    /// - External drops to Finder / Desktop / Chrome / Slack (on-demand `NSFilePromiseProvider`
    ///   for remote files & folders!)
    /// - Internal drops into NyaTerminal's Terminal or File Manager (`NyaPasteboardType.fileRefs` with zero download!).
    @MainActor
    public func makeDragOutWriter(for ref: FileTransferRef) -> any NSPasteboardWriting {
        NyaRemoteFilePromiseProvider(ref: ref, materializer: materializer)
    }

    private func retainProvider(_ provider: LazyRemoteFileDataProvider) {
        providersLock.withLock { $0[ObjectIdentifier(provider)] = provider }
    }

    private func releaseProvider(_ provider: LazyRemoteFileDataProvider) {
        _ = providersLock.withLock { $0.removeValue(forKey: ObjectIdentifier(provider)) }
    }

    fileprivate static func pngDataFromLocalImage(at url: URL) -> Data? {
        if url.pathExtension.lowercased() == "png", let raw = try? Data(contentsOf: url) {
            return raw
        }
        guard let img = NSImage(contentsOf: url) else { return nil }
        return pngData(from: img)
    }

    // MARK: - Copy & Paste Helpers (iOS / UIKit)

    #elseif canImport(UIKit)
    @MainActor
    public func copyPaths(_ paths: [String], to pasteboard: UIPasteboard = .general) {
        guard !paths.isEmpty else { return }
        pasteboard.string = paths.joined(separator: "\n")
    }

    @MainActor
    public func copyText(_ text: String, to pasteboard: UIPasteboard = .general) {
        pasteboard.string = text
    }

    @MainActor
    public func copyImageData(_ data: Data, to pasteboard: UIPasteboard = .general) {
        if let img = UIImage(data: data) {
            pasteboard.image = img
        }
    }

    /// Zero-prompt inspection of `UIPasteboard` using ONLY metadata APIs (`types(forItemSet:)`,
    /// `hasImages`, `hasStrings`). Safe to call from menus and `canPerformAction`.
    @MainActor
    public func inspect(pasteboard: UIPasteboard = .general) -> IOSPasteboardInspection {
        let typeSets = pasteboard.types(forItemSet: nil) ?? []
        return Self.inspectItemTypes(
            typeSets,
            hasImages: pasteboard.hasImages,
            hasStrings: pasteboard.hasStrings
        )
    }

    /// Zero-prompt O(1) check of whether the iOS pasteboard contains pasteable files or images.
    @MainActor
    public func hasPasteableFileOrImage(
        in pasteboard: UIPasteboard = .general,
        allowImageWhenPlainTextPresent: Bool = true
    ) -> Bool {
        let info = inspect(pasteboard: pasteboard)
        return allowImageWhenPlainTextPresent ? info.hasFilesOrImages : info.shouldInterceptTerminalPaste
    }

    /// Synchronous convenience reader for simple callers (reads all images/file URLs synchronously).
    /// Prefer `beginReadingPayload` / `readPayloadAsync` to support async `NSItemProvider`s (Photos & Files).
    @MainActor
    public func readPayload(
        from pasteboard: UIPasteboard = .general,
        allowImageWhenPlainTextPresent: Bool = true
    ) -> ClipboardFilePayload? {
        let info = inspect(pasteboard: pasteboard)
        guard allowImageWhenPlainTextPresent ? info.hasFilesOrImages : info.shouldInterceptTerminalPaste else {
            return nil
        }

        // Check direct local file URLs first.
        let typeSets = pasteboard.types(forItemSet: nil) ?? []
        var fileURLIndices = IndexSet()
        for (idx, types) in typeSets.enumerated() where types.contains(UTType.fileURL.identifier) {
            fileURLIndices.insert(idx)
        }
        if !fileURLIndices.isEmpty,
           let values = pasteboard.values(forPasteboardType: UTType.fileURL.identifier, inItemSet: fileURLIndices) {
            let urls = values.compactMap(Self.decodePasteboardFileURL)
            if !urls.isEmpty {
                return .localURLs(urls)
            }
        }

        // Multi-image synchronous fallback (`pb.images`, NOT singular `pb.image`).
        if let images = pasteboard.images, !images.isEmpty {
            let multi = images.count > 1
            let items: [ClipboardDataItem] = images.enumerated().compactMap { idx, image in
                guard let png = Self.pngData(from: image) else { return nil }
                return ClipboardDataItem(
                    data: png,
                    fileName: Self.timestampedImageName(index: multi ? idx + 1 : nil),
                    isImage: true
                )
            }
            if !items.isEmpty {
                return .dataItems(items)
            }
        }
        return nil
    }

    /// Synchronously inspects the iOS pasteboard and kicks off all `NSItemProvider` loads BEFORE
    /// returning (so UIKit's temporary iOS 16+ paste authorization grant stays active during the
    /// synchronous `paste(_:)` call), returning an async `Task` that resolves to the full ordered
    /// multi-file / multi-image `ClipboardFilePayload`.
    @MainActor
    public func beginReadingPayload(
        from pasteboard: UIPasteboard = .general,
        allowImageWhenPlainTextPresent: Bool = true
    ) -> (inspection: IOSPasteboardInspection, task: Task<ClipboardFilePayload?, Never>)? {
        let inspection = inspect(pasteboard: pasteboard)
        let shouldHandle = allowImageWhenPlainTextPresent
            ? inspection.hasFilesOrImages
            : inspection.shouldInterceptTerminalPaste
        guard shouldHandle else { return nil }

        let typeSets = pasteboard.types(forItemSet: nil) ?? []
        let providers = pasteboard.itemProviders

        // Snapshot ONLY `public.file-url` values synchronously (tiny URL strings, zero image/video decode).
        var directFileURLs: [Int: URL] = [:]
        for (idx, types) in typeSets.enumerated() where types.contains(UTType.fileURL.identifier) {
            if let values = pasteboard.values(
                forPasteboardType: UTType.fileURL.identifier,
                inItemSet: IndexSet(integer: idx)
            ), let first = values.first, let url = Self.decodePasteboardFileURL(first) {
                directFileURLs[idx] = url
            }
        }

        // Legacy fallback when pasteboard advertises images without item providers.
        if providers.isEmpty {
            guard pasteboard.hasImages, let images = pasteboard.images, !images.isEmpty else {
                return nil
            }
            let multi = images.count > 1
            let task = Task.detached(priority: .userInitiated) { () -> ClipboardFilePayload? in
                var items: [ClipboardDataItem] = []
                for (idx, image) in images.enumerated() {
                    if let png = Self.pngData(from: image) {
                        items.append(ClipboardDataItem(
                            data: png,
                            fileName: Self.timestampedImageName(index: multi ? idx + 1 : nil),
                            isImage: true
                        ))
                    }
                }
                return items.isEmpty ? nil : .dataItems(items)
            }
            return (inspection, task)
        }

        let stagingBox = LazyStagingDirectory()
        let slots = OrderedSlotStore<ClipboardFilePayload>(count: providers.count)
        let group = DispatchGroup()
        let multiItem = providers.count > 1
        var kickedOffCount = 0

        for (index, provider) in providers.enumerated() {
            let identifiers = provider.registeredTypeIdentifiers
            let fallbackTypes = index < typeSets.count ? typeSets[index] : []
            let combinedTypes = identifiers.isEmpty ? fallbackTypes : identifiers
            let classification = Self.classifyItemTypes(combinedTypes)

            let shouldLoadItem: Bool
            switch classification {
            case .fileURL, .file, .image:
                shouldLoadItem = true
            case .imageWithPlainText:
                shouldLoadItem = allowImageWhenPlainTextPresent
            case .none:
                shouldLoadItem = false
            }
            guard shouldLoadItem else { continue }

            kickedOffCount += 1
            stagingBox.enterProvider()
            group.enter()
            let batchIndex = multiItem ? index + 1 : nil
            let directURL = directFileURLs[index]

            Self.startLoadingItem(
                provider: provider,
                classification: classification,
                directFileURL: directURL,
                batchIndex: batchIndex,
                staging: stagingBox
            ) { payload in
                if let payload {
                    slots.set(payload, at: index)
                }
                stagingBox.leaveProvider()
                group.leave()
            }
        }

        guard kickedOffCount > 0 else { return nil }

        let task = Task<ClipboardFilePayload?, Never> {
            // Bounded 45-second timeout so a stalled third-party File Provider never hangs paste forever.
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let finished = OSAllocatedUnfairLock<Bool>(initialState: false)
                let resumeOnce: @Sendable () -> Void = {
                    let shouldResume = finished.withLock { done -> Bool in
                        if done { return false }
                        done = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume()
                    }
                }
                group.notify(queue: .global(qos: .userInitiated)) {
                    resumeOnce()
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 45) {
                    resumeOnce()
                }
            }
            let resolved = slots.resolved()
            guard let combined = ClipboardFilePayload.combining(resolved) else {
                stagingBox.markAbandonedForCleanup()
                return nil
            }
            return combined
        }
        return (inspection, task)
    }

    /// Async convenience wrapper over `beginReadingPayload(from:allowImageWhenPlainTextPresent:)`.
    @MainActor
    public func readPayloadAsync(
        from pasteboard: UIPasteboard = .general,
        allowImageWhenPlainTextPresent: Bool = true
    ) async -> ClipboardFilePayload? {
        guard let pending = beginReadingPayload(
            from: pasteboard,
            allowImageWhenPlainTextPresent: allowImageWhenPlainTextPresent
        ) else {
            return nil
        }
        return await pending.task.value
    }

    // MARK: - iOS Per-Item NSItemProvider Loaders

    private static func startLoadingItem(
        provider: NSItemProvider,
        classification: ClipboardItemClassification,
        directFileURL: URL?,
        batchIndex: Int?,
        staging: LazyStagingDirectory,
        completion: @escaping @Sendable (ClipboardFilePayload?) -> Void
    ) {
        switch classification {
        case .fileURL:
            loadFileURLItem(
                provider: provider,
                directFileURL: directFileURL,
                batchIndex: batchIndex,
                staging: staging,
                completion: completion
            )
        case .image, .imageWithPlainText:
            loadImageItem(
                provider: provider,
                batchIndex: batchIndex,
                completion: completion
            )
        case .file(let preferredType):
            loadConcreteFileItem(
                provider: provider,
                preferredType: preferredType,
                batchIndex: batchIndex,
                staging: staging,
                completion: completion
            )
        case .none:
            completion(nil)
        }
    }

    private static func loadFileURLItem(
        provider: NSItemProvider,
        directFileURL: URL?,
        batchIndex: Int?,
        staging: LazyStagingDirectory,
        completion: @escaping @Sendable (ClipboardFilePayload?) -> Void
    ) {
        let concreteType = preferredConcreteFileType(among: provider.registeredTypeIdentifiers)
            ?? provider.registeredTypeIdentifiers
                .compactMap(UTType.init)
                .first(where: { !$0.isDynamic && $0 != .fileURL && $0 != .url })
        let suggestedName = provider.suggestedName
        let box = UncheckedProviderBox(provider: provider)

        // 1. If we already have a directly readable local file URL (e.g. local Files / app container / tests),
        //    copy it into staging off the main thread so large files/folders never stall UI and filename
        //    text representations are never mistaken for file contents.
        if let directFileURL {
            DispatchQueue.global(qos: .userInitiated).async {
                if let staged = stageReadableLocalURL(directFileURL, preferredName: suggestedName, staging: staging) {
                    completion(staged)
                    return
                }
                if let concreteType {
                    loadConcreteFileItem(
                        provider: box.provider,
                        preferredType: concreteType,
                        batchIndex: batchIndex,
                        staging: staging
                    ) { payload in
                        if let payload {
                            completion(payload)
                        } else {
                            loadProviderFileURLFallback(provider: box.provider, staging: staging, completion: completion)
                        }
                    }
                } else {
                    loadProviderFileURLFallback(provider: box.provider, staging: staging, completion: completion)
                }
            }
            return
        }

        // 2. Try loading the concrete file representation from the File Provider (works for iCloud Drive & sandboxed Files!).
        if let concreteType {
            loadConcreteFileItem(
                provider: provider,
                preferredType: concreteType,
                batchIndex: batchIndex,
                staging: staging
            ) { payload in
                if let payload {
                    completion(payload)
                } else {
                    // 3. Final fallback: ask the provider directly for `public.file-url`.
                    loadProviderFileURLFallback(provider: box.provider, staging: staging, completion: completion)
                }
            }
            return
        }

        // 3. No concrete content type listed — load `public.file-url` item directly.
        loadProviderFileURLFallback(provider: provider, staging: staging, completion: completion)
    }

    private static func loadProviderFileURLFallback(
        provider: NSItemProvider,
        staging: LazyStagingDirectory,
        completion: @escaping @Sendable (ClipboardFilePayload?) -> Void
    ) {
        guard provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else {
            completion(nil)
            return
        }
        let suggested = provider.suggestedName
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            guard let url = decodePasteboardFileURL(item),
                  let staged = stageReadableLocalURL(url, preferredName: suggested, staging: staging)
            else {
                completion(nil)
                return
            }
            completion(staged)
        }
    }

    private static func loadConcreteFileItem(
        provider: NSItemProvider,
        preferredType: UTType?,
        batchIndex: Int?,
        staging: LazyStagingDirectory,
        completion: @escaping @Sendable (ClipboardFilePayload?) -> Void
    ) {
        let typeIdentifier = preferredType?.identifier
            ?? preferredConcreteFileType(among: provider.registeredTypeIdentifiers)?.identifier
            ?? provider.registeredTypeIdentifiers.first
        guard let typeIdentifier else {
            completion(nil)
            return
        }
        let resolvedUTType = preferredType ?? UTType(typeIdentifier)
        let suggestedName = provider.suggestedName
        let box = UncheckedProviderBox(provider: provider)

        provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, _ in
            if let url,
               let staged = stageReadableLocalURL(
                   url,
                   preferredName: suggestedName,
                   fallbackExtension: resolvedUTType?.preferredFilenameExtension,
                   staging: staging
               ) {
                completion(staged)
                return
            }
            // Fallback to in-memory data representation if provider does not serve a file URL.
            box.provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { data, _ in
                guard let data, !data.isEmpty else {
                    completion(nil)
                    return
                }
                let fileName = resolvedFileName(
                    suggestedName: suggestedName,
                    preferredExtension: resolvedUTType?.preferredFilenameExtension,
                    isImage: resolvedUTType?.conforms(to: .image) ?? false,
                    index: batchIndex
                )
                completion(.dataItems([
                    ClipboardDataItem(
                        data: data,
                        fileName: fileName,
                        isImage: resolvedUTType?.conforms(to: .image) ?? false
                    )
                ]))
            }
        }
    }

    private static func loadImageItem(
        provider: NSItemProvider,
        batchIndex: Int?,
        completion: @escaping @Sendable (ClipboardFilePayload?) -> Void
    ) {
        let suggestedName = provider.suggestedName
        let box = UncheckedProviderBox(provider: provider)

        // 1. Prefer universally compatible passthrough formats (PNG / JPEG / GIF / WebP / SVG).
        for entry in passthroughImageTypes {
            if provider.hasItemConformingToTypeIdentifier(entry.type.identifier) {
                provider.loadDataRepresentation(forTypeIdentifier: entry.type.identifier) { data, _ in
                    if let data, !data.isEmpty {
                        let name = resolvedFileName(
                            suggestedName: suggestedName,
                            preferredExtension: entry.fileExtension,
                            isImage: true,
                            forceExtension: entry.fileExtension,
                            index: batchIndex
                        )
                        completion(.dataItems([ClipboardDataItem(data: data, fileName: name, isImage: true)]))
                        return
                    }
                    // Retry via file representation or UIImage object if data representation failed.
                    loadImageFallback(
                        provider: box.provider,
                        preferredType: entry.type,
                        passthroughExtension: entry.fileExtension,
                        suggestedName: suggestedName,
                        batchIndex: batchIndex,
                        completion: completion
                    )
                }
                return
            }
        }

        // 2. Transcode HEIC / HEIF / TIFF / BMP / generic image data to orientation-corrected PNG.
        for type in transcodeImageTypes {
            if provider.hasItemConformingToTypeIdentifier(type.identifier) {
                provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
                    if let data, !data.isEmpty,
                       let uiImage = UIImage(data: data),
                       let png = pngData(from: uiImage) {
                        let name = resolvedFileName(
                            suggestedName: suggestedName,
                            preferredExtension: "png",
                            isImage: true,
                            forceExtension: "png",
                            index: batchIndex
                        )
                        completion(.dataItems([ClipboardDataItem(data: png, fileName: name, isImage: true)]))
                        return
                    }
                    loadImageFallback(
                        provider: box.provider,
                        preferredType: type,
                        passthroughExtension: nil,
                        suggestedName: suggestedName,
                        batchIndex: batchIndex,
                        completion: completion
                    )
                }
                return
            }
        }

        // 3. Direct UIImage object loader (e.g. `com.apple.uikit.image`).
        loadUIImageObject(
            provider: provider,
            suggestedName: suggestedName,
            batchIndex: batchIndex,
            completion: completion
        )
    }

    private static func loadImageFallback(
        provider: NSItemProvider,
        preferredType: UTType,
        passthroughExtension: String?,
        suggestedName: String?,
        batchIndex: Int?,
        completion: @escaping @Sendable (ClipboardFilePayload?) -> Void
    ) {
        let box = UncheckedProviderBox(provider: provider)
        provider.loadFileRepresentation(forTypeIdentifier: preferredType.identifier) { url, _ in
            if let url, let raw = try? Data(contentsOf: url), !raw.isEmpty {
                if let ext = passthroughExtension {
                    let name = resolvedFileName(
                        suggestedName: suggestedName ?? url.lastPathComponent,
                        preferredExtension: ext,
                        isImage: true,
                        forceExtension: ext,
                        index: batchIndex
                    )
                    completion(.dataItems([ClipboardDataItem(data: raw, fileName: name, isImage: true)]))
                    return
                }
                if let uiImage = UIImage(data: raw), let png = pngData(from: uiImage) {
                    let name = resolvedFileName(
                        suggestedName: suggestedName ?? url.lastPathComponent,
                        preferredExtension: "png",
                        isImage: true,
                        forceExtension: "png",
                        index: batchIndex
                    )
                    completion(.dataItems([ClipboardDataItem(data: png, fileName: name, isImage: true)]))
                    return
                }
            }
            loadUIImageObject(
                provider: box.provider,
                suggestedName: suggestedName,
                batchIndex: batchIndex,
                completion: completion
            )
        }
    }

    private static func loadUIImageObject(
        provider: NSItemProvider,
        suggestedName: String?,
        batchIndex: Int?,
        completion: @escaping @Sendable (ClipboardFilePayload?) -> Void
    ) {
        guard provider.canLoadObject(ofClass: UIImage.self) else {
            completion(nil)
            return
        }
        provider.loadObject(ofClass: UIImage.self) { object, _ in
            guard let uiImage = object as? UIImage,
                  let png = pngData(from: uiImage)
            else {
                completion(nil)
                return
            }
            let name = resolvedFileName(
                suggestedName: suggestedName,
                preferredExtension: "png",
                isImage: true,
                forceExtension: "png",
                index: batchIndex
            )
            completion(.dataItems([ClipboardDataItem(data: png, fileName: name, isImage: true)]))
        }
    }

    private static func stageReadableLocalURL(
        _ url: URL,
        preferredName: String?,
        fallbackExtension: String? = nil,
        staging: LazyStagingDirectory
    ) -> ClipboardFilePayload? {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return nil }
        guard let dir = staging.ensureDirectory() else { return nil }

        let rawCandidateName: String
        if let preferredName, !preferredName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let trimmed = preferredName.trimmingCharacters(in: .whitespacesAndNewlines)
            let urlExt = url.pathExtension
            if (trimmed as NSString).pathExtension.isEmpty {
                let ext = !urlExt.isEmpty ? urlExt : (fallbackExtension ?? "")
                rawCandidateName = ext.isEmpty ? trimmed : "\(trimmed).\(ext)"
            } else {
                rawCandidateName = trimmed
            }
        } else {
            let base = url.lastPathComponent
            if (base as NSString).pathExtension.isEmpty, let ext = fallbackExtension, !ext.isEmpty {
                rawCandidateName = "\(base).\(ext)"
            } else {
                rawCandidateName = base
            }
        }

        let safeName = sanitizeFileName(rawCandidateName) ?? "file"
        guard let destURL = staging.copyIntoStaging(from: url, preferredName: safeName) else {
            return nil
        }
        return .localURLs([destURL], cleanupDirectories: [dir])
    }

    private static func decodePasteboardFileURL(_ value: Any?) -> URL? {
        guard let value else { return nil }
        let candidate: URL?
        if let url = value as? URL {
            candidate = url
        } else if let data = value as? Data {
            candidate = URL(dataRepresentation: data, relativeTo: nil)
                ?? String(data: data, encoding: .utf8).flatMap { URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        } else if let string = value as? String {
            candidate = URL(string: string.trimmingCharacters(in: .whitespacesAndNewlines))
        } else {
            candidate = nil
        }
        guard let url = candidate, url.isFileURL else { return nil }
        return url
    }

    /// Encodes `UIImage` as PNG, baking EXIF orientation upright whenever `imageOrientation != .up`.
    private static func pngData(from image: UIImage) -> Data? {
        if image.imageOrientation == .up {
            return image.pngData()
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: image.size, format: format)
        let normalized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }
        return normalized.pngData()
    }
    #endif

    // MARK: - Shared Filename Formatting

    public static func timestampedImageName(
        prefix: String = "clipboard",
        fileExtension: String = "png",
        index: Int? = nil
    ) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = fmt.string(from: Date())
        let suffix = UUID().uuidString.prefix(4).lowercased()
        let cleanExt = fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let ext = cleanExt.isEmpty ? "png" : cleanExt
        if let index {
            let padded = String(format: "%02d", index)
            return "\(prefix)-\(stamp)-\(padded)-\(suffix).\(ext)"
        }
        return "\(prefix)-\(stamp)-\(suffix).\(ext)"
    }

    public static func resolvedFileName(
        suggestedName: String?,
        preferredExtension: String?,
        isImage: Bool,
        forceExtension: String? = nil,
        index: Int? = nil
    ) -> String {
        if let suggestedName, let safe = sanitizeFileName(suggestedName) {
            let ns = safe as NSString
            let existingExt = ns.pathExtension
            if let forceExtension, !forceExtension.isEmpty {
                let lowerForce = forceExtension.lowercased()
                if existingExt.lowercased() == lowerForce {
                    return safe
                }
                let stem = existingExt.isEmpty ? safe : ns.deletingPathExtension
                let cleanStem = stem.isEmpty ? (isImage ? "clipboard" : "file") : stem
                return "\(cleanStem).\(lowerForce)"
            }
            if !existingExt.isEmpty {
                return safe
            }
            if let preferredExtension, !preferredExtension.isEmpty {
                return "\(safe).\(preferredExtension)"
            }
            return safe
        }

        let ext = forceExtension ?? preferredExtension ?? (isImage ? "png" : "bin")
        return timestampedImageName(
            prefix: isImage ? "clipboard" : "file",
            fileExtension: ext,
            index: index
        )
    }

    public static func sanitizeFileName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let replaced = String(trimmed.map { ch -> Character in
            if ch == "/" || ch == "\\" || ch.isNewline { return "_" }
            if let ascii = ch.asciiValue, ascii < 0x20 { return "_" }
            return ch
        })
        if replaced == "." || replaced == ".." {
            return nil
        }
        return replaced
    }
}

// MARK: - Concurrency Helpers

private final class OrderedSlotStore<Element: Sendable>: @unchecked Sendable {
    private let lock: OSAllocatedUnfairLock<[Element?]>

    init(count: Int) {
        self.lock = OSAllocatedUnfairLock(initialState: Array(repeating: nil, count: count))
    }

    func set(_ value: Element, at index: Int) {
        lock.withLock { slots in
            if slots.indices.contains(index) {
                slots[index] = value
            }
        }
    }

    func resolved() -> [Element] {
        lock.withLock { $0.compactMap { $0 } }
    }
}

#if canImport(UIKit)
private struct UncheckedProviderBox: @unchecked Sendable {
    let provider: NSItemProvider
}

/// Thread-safe lazy staging directory manager for concurrent `NSItemProvider` file-representation copies.
/// Performs filesystem copies OUTSIDE `OSAllocatedUnfairLock` and reference-counts in-flight providers
/// so abandoned timed-out batches clean up staging directories safely after late providers settle.
private final class LazyStagingDirectory: @unchecked Sendable {
    private struct State {
        var directory: URL?
        var reservedNames: Set<String> = []
        var activeProviders: Int = 0
        var abandoned: Bool = false
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    var createdDirectory: URL? {
        lock.withLock { $0.directory }
    }

    func enterProvider() {
        lock.withLock { $0.activeProviders += 1 }
    }

    func leaveProvider() {
        let dirToDelete: URL? = lock.withLock { st in
            st.activeProviders = max(0, st.activeProviders - 1)
            if st.abandoned && st.activeProviders == 0 {
                let d = st.directory
                st.directory = nil
                return d
            }
            return nil
        }
        if let dirToDelete {
            try? FileManager.default.removeItem(at: dirToDelete)
        }
    }

    func markAbandonedForCleanup() {
        let dirToDelete: URL? = lock.withLock { st in
            st.abandoned = true
            if st.activeProviders == 0 {
                let d = st.directory
                st.directory = nil
                return d
            }
            return nil
        }
        if let dirToDelete {
            try? FileManager.default.removeItem(at: dirToDelete)
        }
    }

    func ensureDirectory() -> URL? {
        let existingOrAbandoned: (dir: URL?, abandoned: Bool) = lock.withLock {
            ($0.directory, $0.abandoned)
        }
        if existingOrAbandoned.abandoned {
            return nil
        }
        if let existing = existingOrAbandoned.dir {
            return existing
        }
        let candidate = FileManager.default.temporaryDirectory
            .appendingPathComponent("nyaterminal-ios-paste-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: true)
        } catch {
            return nil
        }
        let winner: URL? = lock.withLock { st in
            if st.abandoned {
                return nil
            }
            if let existing = st.directory {
                return existing
            }
            st.directory = candidate
            return candidate
        }
        guard let winner else {
            try? FileManager.default.removeItem(at: candidate)
            return nil
        }
        if winner != candidate {
            try? FileManager.default.removeItem(at: candidate)
        }
        return winner
    }

    func copyIntoStaging(from sourceURL: URL, preferredName: String) -> URL? {
        guard let dir = ensureDirectory() else { return nil }
        // Reserve a collision-free filename strictly in memory inside the lock (no filesystem
        // syscalls under the unfair lock), then execute blocking copy outside the lock.
        let dest: URL = lock.withLock { st in
            let base = FileClipboardService.sanitizeFileName(preferredName) ?? "file"
            if !st.reservedNames.contains(base) {
                st.reservedNames.insert(base)
                return dir.appendingPathComponent(base)
            }
            let ns = base as NSString
            let ext = ns.pathExtension
            let stem = ext.isEmpty ? base : ns.deletingPathExtension
            for idx in 1..<10_000 {
                let candidate = ext.isEmpty ? "\(stem) (\(idx))" : "\(stem) (\(idx)).\(ext)"
                if !st.reservedNames.contains(candidate) {
                    st.reservedNames.insert(candidate)
                    return dir.appendingPathComponent(candidate)
                }
            }
            let unique = "\(stem)-\(UUID().uuidString.prefix(6))" + (ext.isEmpty ? "" : ".\(ext)")
            st.reservedNames.insert(unique)
            return dir.appendingPathComponent(unique)
        }
        do {
            try FileManager.default.copyItem(at: sourceURL, to: dest)
            return dest
        } catch {
            return nil
        }
    }
}
#endif

#if canImport(AppKit)
/// AppKit `NSPasteboardItemDataProvider` fulfilling `.fileURL` (and `.png` for images) lazily on demand
/// when an external macOS app pastes (`⌘V`).
private final class LazyRemoteFileDataProvider: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    private let ref: FileTransferRef
    private let siblingPrefetchRefs: [FileTransferRef]
    private let materializer: FileMaterializer
    private let onFinished: (LazyRemoteFileDataProvider) -> Void

    init(
        ref: FileTransferRef,
        siblingPrefetchRefs: [FileTransferRef],
        materializer: FileMaterializer,
        onFinished: @escaping (LazyRemoteFileDataProvider) -> Void
    ) {
        self.ref = ref
        self.siblingPrefetchRefs = siblingPrefetchRefs
        self.materializer = materializer
        self.onFinished = onFinished
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        // Kick off concurrent prefetch for the remaining files in a multi-file copy batch so Finder
        // doesn't serialize N round-trips one by one!
        for sibling in siblingPrefetchRefs {
            materializer.prefetch(sibling, trackTransfer: true)
        }

        guard let localURL = try? materializer.materializeBlocking(ref, trackTransfer: true) else {
            return
        }

        if type == .fileURL {
            item.setData(localURL.dataRepresentation, forType: .fileURL)
        } else if type == .png, let png = FileClipboardService.pngDataFromLocalImage(at: localURL) {
            item.setData(png, forType: .png)
        }
    }

    func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {
        onFinished(self)
    }
}

/// Hybrid `NSFilePromiseProvider` for dragging remote files AND directories out to Finder/Desktop/Chrome
/// (on-demand download upon drop) while ALSO advertising `NyaPasteboardType.fileRefs` for zero-download
/// internal drops onto NyaTerminal's Terminal or File Manager!
private final class NyaRemoteFilePromiseProvider: NSFilePromiseProvider, NSFilePromiseProviderDelegate, @unchecked Sendable {
    private static let sharedQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "moe.lyn.nyaterminal.v2.dragout"
        q.maxConcurrentOperationCount = 4
        q.qualityOfService = .userInitiated
        return q
    }()

    private let ref: FileTransferRef
    private let materializer: FileMaterializer

    @MainActor
    init(ref: FileTransferRef, materializer: FileMaterializer) {
        self.ref = ref
        self.materializer = materializer
        super.init()
        self.fileType = FileClassification.utType(for: ref.name, isDirectory: ref.isDirectory).identifier
        self.delegate = self
    }

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        var types = super.writableTypes(for: pasteboard)
        types.append(NyaPasteboardType.fileRefs)
        return types
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        if type == NyaPasteboardType.fileRefs {
            return try? JSONEncoder().encode([ref])
        }
        return super.pasteboardPropertyList(forType: type)
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        FileClipboardService.sanitizeFileName(ref.name) ?? "file"
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        Self.sharedQueue
    }

    func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        let mat = materializer
        let itemRef = ref
        Task {
            do {
                let cached = try await mat.materialize(itemRef, trackTransfer: true)
                mat.pin(url: cached)
                defer { mat.unpin(url: cached) }
                let fm = FileManager.default
                if fm.fileExists(atPath: url.path) {
                    try fm.removeItem(at: url)
                }
                try fm.copyItem(at: cached, to: url)
                completionHandler(nil)
            } catch {
                completionHandler(error)
            }
        }
    }
}
#endif
