import Foundation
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

/// Unified clipboard & drag-and-drop infrastructure shared between File Manager, Unified Preview, and Terminal.
///
/// Key macOS capability:
/// - Copying remote files (`⌘C`) writes `NyaPasteboardType.fileRefs` eagerly AND attaches a lazy
///   `NSPasteboardItemDataProvider` for `.fileURL` (plus `.png` for single images).
/// - **Zero bytes are downloaded at copy time!**
/// - When the user presses `⌘V` in Finder, Desktop, Chrome, Slack, Notes, etc., macOS invokes
///   `provideDataForType`, which materializes the file on demand via `FileMaterializer` (preserving the exact
///   original filename) and hands Finder the local `file://` URL.
/// - When the user presses `⌘V` inside NyaTerminal's Terminal or File Manager, `readPayload` reads
///   `NyaPasteboardType.fileRefs` directly first, avoiding unnecessary downloads on the same host!
public final class FileClipboardService: @unchecked Sendable {
    public let materializer: FileMaterializer

    #if canImport(AppKit)
    private let providersLock = OSAllocatedUnfairLock<[ObjectIdentifier: LazyRemoteFileDataProvider]>(
        initialState: [:]
    )
    #endif

    public init(materializer: FileMaterializer) {
        self.materializer = materializer
    }

    // MARK: - Copy Helpers

    #if canImport(AppKit)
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

            // Store the entire ref batch on item 0 (or single-ref fallback) so internal NyaTerminal paste
            // reads all copied files eagerly without triggering remote downloads.
            if idx == 0, let refsData = try? encoder.encode(refs) {
                item.setData(refsData, forType: NyaPasteboardType.fileRefs)
            }

            if ref.isLocal, FileManager.default.fileExists(atPath: ref.path) {
                let fileURL = URL(fileURLWithPath: ref.path, isDirectory: ref.isDirectory)
                item.setData(fileURL.dataRepresentation, forType: .fileURL)
                if isSingleImage {
                    let sizeBytes = (try? FileManager.default.attributesOfItem(atPath: ref.path)[.size] as? UInt64) ?? ref.size
                    if sizeBytes <= 4 * 1024 * 1024, let png = Self.pngDataFromLocalImage(at: fileURL) {
                        item.setData(png, forType: .png)
                    }
                }
            } else {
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
            }

            pbItems.append(item)
        }

        pasteboard.writeObjects(pbItems)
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

    /// Lightweight O(1) check of whether the pasteboard holds pasteable files or image data.
    /// ONLY inspects `pasteboard.types` — NEVER triggers lazy `NSPasteboardItemDataProvider` downloads!
    @MainActor
    public func hasPasteableFileOrImage(in pasteboard: NSPasteboard = .general) -> Bool {
        guard let types = pasteboard.types else { return false }
        if types.contains(NyaPasteboardType.fileRefs) { return true }
        if types.contains(.fileURL) { return true }
        if types.contains(.png) || types.contains(.tiff) { return true }
        return false
    }

    /// Reads files, NyaTerminal file refs, or image data from any `NSPasteboard` (general clipboard OR drag pasteboard).
    ///
    /// Precedence:
    /// 1. `NyaPasteboardType.fileRefs` (zero download for internal NyaTerminal file copy/drag!)
    /// 2. Local `.fileURL` items (Finder / external apps)
    /// 3. Raw `.png` / `.tiff` / `NSImage` data (screenshots, browser images)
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

        // 2. Check standard local file URLs (Finder copy / drag).
        if let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty {
            return .localURLs(urls)
        }

        // 3. Check image data (screenshots / browser image copy or drag).
        if !allowImageWhenPlainTextPresent {
            let hasPlainText = !(pasteboard.string(forType: .string)?.isEmpty ?? true)
            if hasPlainText {
                return nil
            }
        }

        if let png = pasteboard.data(forType: .png), !png.isEmpty {
            return .imageData(png, fileName: Self.timestampedImageName())
        }
        if let tiff = pasteboard.data(forType: .tiff),
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            return .imageData(png, fileName: Self.timestampedImageName())
        }
        if let image = NSImage(pasteboard: pasteboard),
           let tiff = image.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            return .imageData(png, fileName: Self.timestampedImageName())
        }

        return nil
    }

    /// Creates a native AppKit drag writer supporting BOTH:
    /// - External drops to Finder / Desktop / Chrome / Slack (direct `.fileURL` for local, on-demand
    ///   `NSFilePromiseProvider` for remote files & folders!)
    /// - Internal drops into NyaTerminal's Terminal or File Manager (`NyaPasteboardType.fileRefs` with zero download!).
    @MainActor
    public func makeDragOutWriter(for ref: FileTransferRef) -> any NSPasteboardWriting {
        if ref.isLocal, FileManager.default.fileExists(atPath: ref.path) {
            let item = NSPasteboardItem()
            let fileURL = URL(fileURLWithPath: ref.path, isDirectory: ref.isDirectory)
            item.setData(fileURL.dataRepresentation, forType: .fileURL)
            if let encoded = try? JSONEncoder().encode([ref]) {
                item.setData(encoded, forType: NyaPasteboardType.fileRefs)
            }
            return item
        }
        return NyaRemoteFilePromiseProvider(ref: ref, materializer: materializer)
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
        guard let img = NSImage(contentsOf: url),
              let tiff = img.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff)
        else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    #elseif canImport(UIKit)
    @MainActor
    public func copyPaths(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        UIPasteboard.general.string = paths.joined(separator: "\n")
    }

    @MainActor
    public func copyText(_ text: String) {
        UIPasteboard.general.string = text
    }

    @MainActor
    public func copyImageData(_ data: Data) {
        if let img = UIImage(data: data) {
            UIPasteboard.general.image = img
        }
    }

    @MainActor
    public func readPayload(allowImageWhenPlainTextPresent: Bool = true) -> ClipboardFilePayload? {
        let pb = UIPasteboard.general
        if !allowImageWhenPlainTextPresent, !(pb.string?.isEmpty ?? true) {
            return nil
        }
        if let image = pb.image, let png = image.pngData() {
            return .imageData(png, fileName: Self.timestampedImageName())
        }
        return nil
    }
    #endif

    public static func timestampedImageName(prefix: String = "clipboard") -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = fmt.string(from: Date())
        let suffix = UUID().uuidString.prefix(4).lowercased()
        return "\(prefix)-\(stamp)-\(suffix).png"
    }
}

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
        let clean = ref.name.replacingOccurrences(of: "/", with: "_")
        return clean.isEmpty ? "file" : clean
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
