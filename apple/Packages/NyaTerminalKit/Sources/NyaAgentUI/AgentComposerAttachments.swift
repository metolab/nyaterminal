import Foundation
import ImageIO
import NyaCore
import NyaFilesUI
import SwiftUI
import UniformTypeIdentifiers

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Unified Inline Composer Token (File / Image / Pasted Text)

public struct AgentComposerItem: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var kind: Kind
    public var isUploading: Bool
    public var uploadError: String?

    public enum Kind: Equatable, Sendable {
        case file(
            path: String,
            displayName: String,
            sizeBytes: Int64?,
            isDirectory: Bool
        )
        case image(
            path: String,
            displayName: String,
            mimeType: String,
            localPreviewPath: String?,
            thumbnailData: Data?,
            pixelWidth: Int?,
            pixelHeight: Int?,
            sizeBytes: Int64?
        )
        case pastedText(
            index: Int,
            content: String
        )
    }

    public init(
        id: UUID = UUID(),
        kind: Kind,
        isUploading: Bool = false,
        uploadError: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.isUploading = isUploading
        self.uploadError = uploadError
    }

    public var isImage: Bool {
        if case .image = kind { return true }
        return false
    }

    public var isFile: Bool {
        if case .file = kind { return true }
        return false
    }

    public var isPastedText: Bool {
        if case .pastedText = kind { return true }
        return false
    }

    public var hostPath: String? {
        switch kind {
        case .file(let path, _, _, _):
            return path.isEmpty ? nil : path
        case .image(let path, _, _, _, _, _, _, _):
            return path.isEmpty ? nil : path
        case .pastedText:
            return nil
        }
    }

    public var chipTitle: String {
        switch kind {
        case .file(_, let displayName, _, let isDirectory):
            return isDirectory ? "\(displayName)/" : displayName
        case .image(_, let displayName, _, _, _, _, _, _):
            return displayName
        case .pastedText(let index, let content):
            let lines = Self.lineCount(of: content)
            if lines >= 2 {
                return "Pasted text #\(index) +\(lines) lines"
            }
            return "Pasted text #\(index) +\(content.count) chars"
        }
    }

    /// Compact inline pill label matching Claude Code's inline style.
    public var inlinePillLabel: String {
        switch kind {
        case .file(_, let displayName, _, let isDirectory):
            return isDirectory ? "@\(displayName)/" : "@\(displayName)"
        case .image(_, let displayName, _, _, _, _, _, _):
            return displayName
        case .pastedText:
            return chipTitle
        }
    }

    /// Human-readable inline text marker embedded into sent prompts / timeline transcripts.
    public var promptInlineMarker: String {
        switch kind {
        case .file(_, let displayName, _, let isDirectory):
            return isDirectory ? "@\(displayName)/" : "@\(displayName)"
        case .image(_, let displayName, _, _, _, _, _, _):
            return "[\(displayName)]"
        case .pastedText:
            return "[\(chipTitle)]"
        }
    }

    public var secondaryMeta: String? {
        if isUploading { return "uploading…" }
        if uploadError != nil { return "failed" }
        switch kind {
        case .file(_, _, let sizeBytes, let isDirectory):
            if isDirectory { return "dir" }
            if let sizeBytes, sizeBytes > 0 { return Self.formatByteSize(sizeBytes) }
            return nil
        case .image(_, _, _, _, _, let w, let h, let sizeBytes):
            if let w, let h, w > 0, h > 0 {
                return "\(w)×\(h)"
            }
            if let sizeBytes, sizeBytes > 0 { return Self.formatByteSize(sizeBytes) }
            return nil
        case .pastedText:
            return nil
        }
    }

    public func toWireAttachment() -> AgentAttachment? {
        guard !isUploading, uploadError == nil else { return nil }
        switch kind {
        case .file(let path, _, _, _):
            guard !path.isEmpty else { return nil }
            return AgentAttachment(kind: .file, path: path, mimeType: nil)
        case .image(let path, _, let mimeType, _, _, _, _, _):
            guard !path.isEmpty else { return nil }
            return AgentAttachment(kind: .image, path: path, mimeType: mimeType)
        case .pastedText:
            return nil
        }
    }

    // MARK: - Pasted Text Threshold & Helpers

    public static let collapseLineThreshold = 6
    public static let collapseCharThreshold = 450

    public static func shouldCollapsePastedText(_ raw: String) -> Bool {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if normalized.count >= collapseCharThreshold { return true }
        return lineCount(of: normalized) >= collapseLineThreshold
    }

    public static func lineCount(of text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var count = 1
        for byte in text.utf8 where byte == 0x0A {
            count += 1
        }
        return count
    }

    /// Bounded O(K) line extractor that stops immediately after `maxLines` newlines.
    public static func firstLines(of text: String, maxLines: Int) -> (lines: [String], hasMore: Bool) {
        guard !text.isEmpty, maxLines > 0 else { return ([], false) }
        var result: [String] = []
        result.reserveCapacity(min(maxLines, 64))
        var lineStart = text.startIndex
        var idx = text.startIndex
        while idx < text.endIndex {
            if text[idx] == "\n" {
                result.append(String(text[lineStart..<idx]))
                idx = text.index(after: idx)
                lineStart = idx
                if result.count >= maxLines {
                    return (result, idx < text.endIndex)
                }
                continue
            }
            idx = text.index(after: idx)
        }
        if result.count < maxLines {
            result.append(String(text[lineStart..<text.endIndex]))
        }
        return (result, false)
    }

    public static func formatByteSize(_ bytes: Int64) -> String {
        if bytes >= 1_048_576 {
            return String(format: "%.1f MB", Double(bytes) / 1_048_576.0)
        }
        if bytes >= 1024 {
            return "\(max(1, bytes / 1024)) KB"
        }
        return "\(bytes) B"
    }

    public static func guessImageMime(for fileName: String) -> String {
        let ext = (fileName as NSString).pathExtension.lowercased()
        switch ext {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "svg": return "image/svg+xml"
        case "heic", "heif": return "image/heic"
        case "bmp": return "image/bmp"
        case "tiff", "tif": return "image/tiff"
        default: return "image/png"
        }
    }

    public static func isImageFileName(_ name: String) -> Bool {
        FileClassification.classify(name: name, isDirectory: false) == .image
    }

    public static func transcodeToPNG(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutable as Data
    }

    public static func makeThumbnailInfo(
        from data: Data,
        maxPixelSize: Int = 720
    ) -> (thumbnailData: Data?, width: Int?, height: Int?) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return (nil, nil, nil)
        }
        var width: Int?
        var height: Int?
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            var w = props[kCGImagePropertyPixelWidth] as? Int
            var h = props[kCGImagePropertyPixelHeight] as? Int
            if let orient = props[kCGImagePropertyOrientation] as? Int, orient >= 5 && orient <= 8 {
                swap(&w, &h)
            }
            width = w
            height = h
        }

        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: false,
        ]
        guard let cgThumb = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
            return (nil, width, height)
        }
        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable, UTType.png.identifier as CFString, 1, nil) else {
            return (nil, width, height)
        }
        CGImageDestinationAddImage(dest, cgThumb, nil)
        guard CGImageDestinationFinalize(dest) else {
            return (nil, width, height)
        }
        return (mutable as Data, width ?? cgThumb.width, height ?? cgThumb.height)
    }

    public static func makeThumbnailInfo(
        fromFileURL url: URL,
        maxPixelSize: Int = 720
    ) -> (thumbnailData: Data?, width: Int?, height: Int?) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return (nil, nil, nil)
        }
        var width: Int?
        var height: Int?
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            var w = props[kCGImagePropertyPixelWidth] as? Int
            var h = props[kCGImagePropertyPixelHeight] as? Int
            if let orient = props[kCGImagePropertyOrientation] as? Int, orient >= 5 && orient <= 8 {
                swap(&w, &h)
            }
            width = w
            height = h
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: false,
        ]
        guard let cgThumb = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
            return (nil, width, height)
        }
        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable, UTType.png.identifier as CFString, 1, nil) else {
            return (nil, width, height)
        }
        CGImageDestinationAddImage(dest, cgThumb, nil)
        guard CGImageDestinationFinalize(dest) else {
            return (nil, width, height)
        }
        return (mutable as Data, width ?? cgThumb.width, height ?? cgThumb.height)
    }

    /// Backwards-compatible helper assembling a plain draft + explicit items array.
    public static func composeSubmission(
        draftText: String,
        items: [AgentComposerItem]
    ) -> (text: String, attachments: [AgentAttachment], optimisticDisplayText: String) {
        var lookup: [UUID: AgentComposerItem] = [:]
        var draft = draftText
        for item in items {
            lookup[item.id] = item
            let marker = AgentInlineDraftCodec.sentinel(for: item.id)
            if !draft.contains(marker) {
                if !draft.isEmpty && !draft.hasSuffix(" ") && !draft.hasSuffix("\n") {
                    draft.append(" ")
                }
                draft.append(marker)
            }
        }
        let composed = AgentInlineDraftCodec.composeForSubmission(draft: draft, tokens: lookup)
        return (composed.promptText, composed.attachments, composed.displayText)
    }
}

// MARK: - Inline Draft Serialization Codec (PUA Sentinels Inside `draftText`)

public enum AgentInlineDraftPart: Equatable, Sendable {
    case text(String)
    case token(UUID)
}

public struct AgentComposedSubmission: Equatable, Sendable {
    /// Text sent to the daemon/provider (inline `[Image #1]`/`@file` preserved + pasted text expanded).
    public let promptText: String
    /// Compact display text keeping inline `[Image #1]`/`@file`/`[Pasted text #1 +N lines]` markers.
    public let displayText: String
    /// Canonical `AgentAttachment` payload sent to all providers (`agy`, `claude`, `codex`).
    public let attachments: [AgentAttachment]
    /// Ordered inline items actually referenced in this submission (for dialogue hover/expand).
    public let referencedItems: [AgentComposerItem]
}

public enum AgentInlineDraftCodec {
    public static let sentinelStart: Character = "\u{E000}"
    public static let sentinelEnd: Character = "\u{E001}"

    public static func sentinel(for id: UUID) -> String {
        "\(sentinelStart)\(id.uuidString)\(sentinelEnd)"
    }

    public static func containsAnySentinel(_ raw: String) -> Bool {
        raw.contains(sentinelStart)
    }

    /// Splits a serialized draft string into ordered plain-text and inline-token segments.
    public static func parseParts(_ raw: String) -> [AgentInlineDraftPart] {
        guard raw.contains(sentinelStart) else {
            return raw.isEmpty ? [] : [.text(raw)]
        }
        var parts: [AgentInlineDraftPart] = []
        var cursor = raw.startIndex
        while cursor < raw.endIndex {
            guard let start = raw[cursor...].firstIndex(of: sentinelStart) else {
                let tail = String(raw[cursor...])
                if !tail.isEmpty { parts.append(.text(tail)) }
                break
            }
            if start > cursor {
                parts.append(.text(String(raw[cursor..<start])))
            }
            let idStart = raw.index(after: start)
            if let end = raw[idStart...].firstIndex(of: sentinelEnd),
               let uuid = UUID(uuidString: String(raw[idStart..<end])) {
                parts.append(.token(uuid))
                cursor = raw.index(after: end)
            } else {
                // Malformed sentinel fallback: advance past sentinelStart safely.
                cursor = idStart
            }
        }
        return parts
    }

    /// Returns all active `AgentComposerItem`s currently present in `draft`, in left-to-right order.
    /// Supports both macOS PUA sentinels (`\u{E000}<UUID>\u{E001}`) and iOS human-readable markers
    /// (`[Image #1]`, `@App.swift`, `[Pasted text #1 +N lines]`).
    public static func orderedTokens(
        in draft: String,
        lookup: [UUID: AgentComposerItem]
    ) -> [AgentComposerItem] {
        guard !draft.isEmpty, !lookup.isEmpty else { return [] }
        if draft.contains(sentinelStart) {
            var out: [AgentComposerItem] = []
            for part in parseParts(draft) {
                if case .token(let id) = part, let item = lookup[id] {
                    out.append(item)
                }
            }
            return out
        }
        // iOS / plain-text fallback: match visible inline markers in left-to-right order.
        var matched: [(String.Index, AgentComposerItem)] = []
        for item in lookup.values {
            if let r = draft.range(of: item.promptInlineMarker) {
                matched.append((r.lowerBound, item))
            }
        }
        matched.sort { $0.0 < $1.0 }
        return matched.map(\.1)
    }

    /// Removes a single occurrence of a token sentinel or human-readable marker cleanly.
    public static func removingToken(
        _ id: UUID,
        from draft: String,
        fallbackMarker: String? = nil
    ) -> String {
        let sent = sentinel(for: id)
        if draft.contains(sent) {
            var next = draft.replacingOccurrences(of: sent + " ", with: "")
            next = next.replacingOccurrences(of: " " + sent, with: "")
            next = next.replacingOccurrences(of: sent, with: "")
            return next
        }
        guard let marker = fallbackMarker, !marker.isEmpty else { return draft }
        var next = draft
        if let r = next.range(of: marker + " ") {
            next.removeSubrange(r)
        } else if let r = next.range(of: " " + marker) {
            next.removeSubrange(r)
        } else if let r = next.range(of: marker) {
            next.removeSubrange(r)
        }
        return next
    }

    /// Replaces an inline token sentinel or human-readable marker in-place with plain text.
    public static func replacingToken(
        _ id: UUID,
        with replacement: String,
        in draft: String,
        fallbackMarker: String? = nil
    ) -> String {
        let marker = draft.contains(sentinel(for: id))
            ? sentinel(for: id)
            : (fallbackMarker ?? sentinel(for: id))
        return draft.replacingOccurrences(of: marker, with: replacement)
    }

    /// Human-readable single-string form (for `QUEUE` bar preview & `sentHistory`).
    public static func humanReadableText(
        from draft: String,
        tokens: [UUID: AgentComposerItem]
    ) -> String {
        var out = ""
        for part in parseParts(draft) {
            switch part {
            case .text(let s):
                out.append(s)
            case .token(let id):
                if let item = tokens[id] {
                    out.append(item.promptInlineMarker)
                }
            }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Composes a serialized draft with inline tokens into the canonical submission payload:
    /// - Inline `.image` and `.file` tokens remain cleanly visible inline in `promptText` AND
    ///   are attached as `AgentAttachment` so `agy`/`claude`/`codex` receive full images/files AND
    ///   the daemon's echoed user message NEVER loses them!
    /// - Inline `.pastedText` tokens expand inline in `promptText` for the model while staying
    ///   compact & expandable in `displayText` / dialogue metadata!
    public static func composeForSubmission(
        draft: String,
        tokens: [UUID: AgentComposerItem]
    ) -> AgentComposedSubmission {
        if !draft.contains(sentinelStart) && !tokens.isEmpty {
            // Plain-text / iOS mode where markers like `[Image #1]` live directly in `draft`.
            let ordered = orderedTokens(in: draft, lookup: tokens)
            var promptOut = draft
            let displayOut = draft
            var attachments: [AgentAttachment] = []
            var referenced: [AgentComposerItem] = []
            var seenKeys: Set<String> = []
            for item in ordered where !item.isUploading && item.uploadError == nil {
                referenced.append(item)
                switch item.kind {
                case .image(let path, _, let mimeType, _, _, _, _, _):
                    if !path.isEmpty, seenKeys.insert("img:\(path)").inserted {
                        attachments.append(AgentAttachment(kind: .image, path: path, mimeType: mimeType))
                    }
                case .file(let path, _, _, _):
                    if !path.isEmpty, seenKeys.insert("file:\(path)").inserted {
                        attachments.append(AgentAttachment(kind: .file, path: path, mimeType: nil))
                    }
                case .pastedText(_, let content):
                    promptOut = promptOut.replacingOccurrences(of: item.promptInlineMarker, with: "\n\(content)\n")
                }
            }
            let cleanPrompt = promptOut.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanDisplay = displayOut.trimmingCharacters(in: .whitespacesAndNewlines)
            return AgentComposedSubmission(
                promptText: cleanPrompt,
                displayText: cleanDisplay.isEmpty ? cleanPrompt : cleanDisplay,
                attachments: attachments,
                referencedItems: referenced
            )
        }

        let parts = parseParts(draft)
        var promptOut = ""
        var displayOut = ""
        var attachments: [AgentAttachment] = []
        var referenced: [AgentComposerItem] = []
        var seenAttachmentKeys: Set<String> = []

        for part in parts {
            switch part {
            case .text(let s):
                promptOut.append(s)
                displayOut.append(s)
            case .token(let id):
                guard let item = tokens[id], !item.isUploading, item.uploadError == nil else { continue }
                referenced.append(item)
                switch item.kind {
                case .image(let path, _, let mimeType, _, _, _, _, _):
                    let marker = item.promptInlineMarker
                    promptOut.append(marker)
                    displayOut.append(marker)
                    if !path.isEmpty {
                        let key = "img:\(path)"
                        if seenAttachmentKeys.insert(key).inserted {
                            attachments.append(AgentAttachment(kind: .image, path: path, mimeType: mimeType))
                        }
                    }
                case .file(let path, _, _, _):
                    let marker = item.promptInlineMarker
                    promptOut.append(marker)
                    displayOut.append(marker)
                    if !path.isEmpty {
                        let key = "file:\(path)"
                        if seenAttachmentKeys.insert(key).inserted {
                            attachments.append(AgentAttachment(kind: .file, path: path, mimeType: nil))
                        }
                    }
                case .pastedText(_, let content):
                    let marker = item.promptInlineMarker
                    displayOut.append(marker)
                    if !promptOut.isEmpty && !promptOut.hasSuffix("\n") {
                        promptOut.append("\n")
                    }
                    promptOut.append(content)
                    if !content.hasSuffix("\n") {
                        promptOut.append("\n")
                    }
                }
            }
        }

        let cleanPrompt = promptOut.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanDisplay = displayOut.trimmingCharacters(in: .whitespacesAndNewlines)
        return AgentComposedSubmission(
            promptText: cleanPrompt,
            displayText: cleanDisplay.isEmpty ? cleanPrompt : cleanDisplay,
            attachments: attachments,
            referencedItems: referenced
        )
    }
}

// MARK: - Sent User Prompt Metadata Record (Preserves Interactive Dialogue Pills)

public struct AgentSentPromptRecord: Equatable, Sendable {
    public let id: UUID
    public var boundItemId: String?
    public let sentPromptText: String
    public let displayText: String
    public let items: [AgentComposerItem]

    public init(
        id: UUID = UUID(),
        boundItemId: String? = nil,
        sentPromptText: String,
        displayText: String,
        items: [AgentComposerItem]
    ) {
        self.id = id
        self.boundItemId = boundItemId
        self.sentPromptText = sentPromptText
        self.displayText = displayText
        self.items = items
    }
}

// MARK: - Platform Image Helper

enum AgentPlatformImage {
    static func swiftUIImage(from data: Data?) -> Image? {
        guard let data, !data.isEmpty else { return nil }
        #if canImport(AppKit)
        guard let ns = NSImage(data: data) else { return nil }
        return Image(nsImage: ns)
        #elseif canImport(UIKit)
        guard let ui = UIImage(data: data) else { return nil }
        return Image(uiImage: ui)
        #else
        return nil
        #endif
    }
}

// MARK: - Lazy File / Image Preview Cache (Bounded, Host-Aware)

@MainActor
@Observable
final class AgentAttachmentPreviewCache {
    static let shared = AgentAttachmentPreviewCache()

    struct FileSnippet: Equatable {
        let text: String?
        let isBinary: Bool
        let truncated: Bool
        let byteSize: Int64?
        let error: String?
    }

    enum CachedImagePreview: Equatable {
        case thumbnail(Data)
        case unavailable(String)
    }

    private var fileSnippets: [String: FileSnippet] = [:]
    private var transientFileErrors: [String: String] = [:]
    private var loadingFileKeys: Set<String> = []
    private var remoteImages: [String: CachedImagePreview] = [:]
    private var loadingImageKeys: Set<String> = []

    private init() {}

    func snippet(for nodeId: String, path: String) -> FileSnippet? {
        let key = "\(nodeId)::\(path)"
        if let cached = fileSnippets[key] { return cached }
        if let err = transientFileErrors[key] {
            return FileSnippet(text: nil, isBinary: false, truncated: false, byteSize: nil, error: err)
        }
        return nil
    }

    func imagePreview(for nodeId: String, path: String) -> CachedImagePreview? {
        remoteImages["\(nodeId)::\(path)"]
    }

    func thumbnail(for nodeId: String, path: String) -> Data? {
        if case .thumbnail(let data) = remoteImages["\(nodeId)::\(path)"] {
            return data
        }
        return nil
    }

    func loadFileSnippetIfNeeded(nodeId: String, path: String, store: FleetStore) {
        let key = "\(nodeId)::\(path)"
        guard fileSnippets[key] == nil, !loadingFileKeys.contains(key) else { return }
        transientFileErrors.removeValue(forKey: key)
        loadingFileKeys.insert(key)

        let isLocalHost = store.nodes.first(where: { $0.nodeId == nodeId })?.activeCarrier == "local"
        Task { @MainActor [weak self, weak store] in
            defer { self?.loadingFileKeys.remove(key) }
            if isLocalHost, FileManager.default.fileExists(atPath: path) {
                let snippet = await Task.detached(priority: .utility) {
                    Self.readLocalSnippet(path: path)
                }.value
                if snippet.error == nil {
                    self?.storeSnippet(snippet, key: key)
                } else if let err = snippet.error {
                    self?.transientFileErrors[key] = err
                }
                return
            }
            guard let store else { return }
            do {
                let res = try await store.readFileRange(
                    nodeId: nodeId,
                    path: path,
                    offset: 0,
                    length: 8192
                )
                let snippet = Self.decodeSnippet(
                    data: res.data,
                    totalSize: Int64(res.totalSize),
                    eof: res.eof
                )
                self?.storeSnippet(snippet, key: key)
            } catch {
                self?.transientFileErrors[key] = error.nyaDisplayMessage
            }
        }
    }

    func loadImageThumbnailIfNeeded(nodeId: String, path: String, localPreviewPath: String?, store: FleetStore) {
        let key = "\(nodeId)::\(path)"
        guard remoteImages[key] == nil, !loadingImageKeys.contains(key) else { return }
        loadingImageKeys.insert(key)

        let isLocalHost = store.nodes.first(where: { $0.nodeId == nodeId })?.activeCarrier == "local"
        Task { @MainActor [weak self, weak store] in
            defer { self?.loadingImageKeys.remove(key) }
            if let localPath = localPreviewPath, FileManager.default.fileExists(atPath: localPath) {
                let thumb = await Task.detached(priority: .utility) {
                    AgentComposerItem.makeThumbnailInfo(fromFileURL: URL(fileURLWithPath: localPath)).thumbnailData
                }.value
                if let thumb {
                    self?.storeImage(.thumbnail(thumb), key: key)
                    return
                }
            }
            if isLocalHost, FileManager.default.fileExists(atPath: path) {
                let thumb = await Task.detached(priority: .utility) {
                    AgentComposerItem.makeThumbnailInfo(fromFileURL: URL(fileURLWithPath: path)).thumbnailData
                }.value
                if let thumb {
                    self?.storeImage(.thumbnail(thumb), key: key)
                    return
                }
            }
            guard let store else { return }
            do {
                let res = try await store.readFileRange(
                    nodeId: nodeId,
                    path: path,
                    offset: 0,
                    length: 2_097_152
                )
                if !res.eof {
                    let sizeLabel = res.totalSize > 0
                        ? AgentComposerItem.formatByteSize(Int64(res.totalSize))
                        : "> 2 MB"
                    self?.storeImage(.unavailable("Remote image (\(sizeLabel)) — click open ↗"), key: key)
                    return
                }
                if !res.data.isEmpty {
                    let thumb = await Task.detached(priority: .utility) {
                        AgentComposerItem.makeThumbnailInfo(from: res.data).thumbnailData
                    }.value
                    if let thumb {
                        self?.storeImage(.thumbnail(thumb), key: key)
                        return
                    }
                }
                self?.storeImage(.unavailable("Preview unavailable — click open ↗"), key: key)
            } catch {
                self?.storeImage(.unavailable("Preview unavailable (\(error.nyaDisplayMessage))"), key: key)
            }
        }
    }

    private func storeSnippet(_ snippet: FileSnippet, key: String) {
        if fileSnippets.count > 48 {
            fileSnippets.removeAll(keepingCapacity: true)
        }
        fileSnippets[key] = snippet
    }

    private func storeImage(_ preview: CachedImagePreview, key: String) {
        if remoteImages.count > 24 {
            remoteImages.removeAll(keepingCapacity: true)
        }
        remoteImages[key] = preview
    }

    private nonisolated static func readLocalSnippet(path: String) -> FileSnippet {
        let url = URL(fileURLWithPath: path)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
            return FileSnippet(text: nil, isBinary: false, truncated: false, byteSize: nil, error: "File not found")
        }
        if isDir.boolValue {
            let entries = (try? FileManager.default.contentsOfDirectory(atPath: path))?.sorted() ?? []
            let preview = entries.prefix(24).joined(separator: "\n")
            return FileSnippet(
                text: preview.isEmpty ? "(empty directory)" : preview,
                isBinary: false,
                truncated: entries.count > 24,
                byteSize: nil,
                error: nil
            )
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let total = (attrs?[.size] as? NSNumber)?.int64Value
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return FileSnippet(text: nil, isBinary: false, truncated: false, byteSize: total, error: "Unreadable file")
        }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: 8192)) ?? Data()
        let eof = (total ?? Int64(data.count)) <= Int64(data.count)
        return decodeSnippet(data: data, totalSize: total, eof: eof)
    }

    private nonisolated static func decodeSnippet(data: Data, totalSize: Int64?, eof: Bool) -> FileSnippet {
        if data.isEmpty {
            return FileSnippet(text: "(empty file)", isBinary: false, truncated: false, byteSize: totalSize, error: nil)
        }
        if data.prefix(1024).contains(0) {
            return FileSnippet(text: nil, isBinary: true, truncated: false, byteSize: totalSize, error: nil)
        }
        let raw = String(decoding: data, as: UTF8.self)
        let extracted = AgentComposerItem.firstLines(of: raw, maxLines: 80)
        return FileSnippet(
            text: extracted.lines.joined(separator: "\n"),
            isBinary: false,
            truncated: !eof || extracted.hasMore,
            byteSize: totalSize,
            error: nil
        )
    }
}

// MARK: - Reusable Non-Activating Hover Preview Card (Shared by Composer & Timeline!)

struct AgentTokenHoverPreviewCard: View {
    let item: AgentComposerItem
    let nodeId: String
    let cwd: String?
    let store: FleetStore
    let hintText: String
    var maxWidth: CGFloat = 410

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let err = item.uploadError {
                Text("Upload failed: \(err)")
                    .font(AgentTheme.mono(11))
                    .foregroundStyle(AgentTheme.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                switch item.kind {
                case .image(let path, let displayName, _, let localPath, let thumbData, let w, let h, let size):
                    let cached = path.isEmpty ? nil : AgentAttachmentPreviewCache.shared.imagePreview(for: nodeId, path: path)
                    let resolvedData: Data? = {
                        if let thumbData { return thumbData }
                        if case .thumbnail(let d) = cached { return d }
                        return nil
                    }()
                    Group {
                        if let img = AgentPlatformImage.swiftUIImage(from: resolvedData) {
                            img
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(maxWidth: 320, maxHeight: 220)
                                .clipShape(RoundedRectangle(cornerRadius: 5))
                        } else if case .unavailable(let note) = cached {
                            Text(note)
                                .font(AgentTheme.mono(11))
                                .foregroundStyle(AgentTheme.fgDim)
                        } else {
                            Text(item.isUploading ? "◌ Uploading image…" : "Loading image preview…")
                                .font(AgentTheme.mono(11))
                                .foregroundStyle(AgentTheme.fgDim)
                        }
                    }
                    .task(id: "\(nodeId)::\(path)") {
                        if thumbData == nil && !path.isEmpty {
                            AgentAttachmentPreviewCache.shared.loadImageThumbnailIfNeeded(
                                nodeId: nodeId,
                                path: path,
                                localPreviewPath: localPath,
                                store: store
                            )
                        }
                    }

                    HStack(spacing: 6) {
                        Text(displayName)
                            .font(AgentTheme.mono(11, weight: .semibold))
                            .foregroundStyle(AgentTheme.fg)
                            .lineLimit(1)
                        if let w, let h, w > 0, h > 0 {
                            Text("\(w)×\(h)")
                                .font(AgentTheme.mono(10.5))
                                .foregroundStyle(AgentTheme.fgDim)
                        }
                        if let size, size > 0 {
                            Text(AgentComposerItem.formatByteSize(size))
                                .font(AgentTheme.mono(10.5))
                                .foregroundStyle(AgentTheme.fgDim)
                        }
                    }
                    if !hintText.isEmpty {
                        Text(hintText)
                            .font(AgentTheme.mono(10))
                            .foregroundStyle(AgentTheme.fgMuted)
                    }

                case .file(let path, let displayName, let size, _):
                    Text(path.isEmpty ? displayName : AgentFormatters.displayRelativePath(path, cwd: cwd))
                        .font(AgentTheme.mono(11, weight: .semibold))
                        .foregroundStyle(AgentTheme.fg)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Group {
                        if let snippet = path.isEmpty ? nil : AgentAttachmentPreviewCache.shared.snippet(for: nodeId, path: path) {
                            if let text = snippet.text {
                                let preview = AgentComposerItem.firstLines(of: text, maxLines: 14).lines.joined(separator: "\n")
                                let ext = (displayName as NSString).pathExtension
                                let highlighted = AgentRenderCache.shared.highlightedCode(
                                    code: preview,
                                    language: ext,
                                    isDark: colorScheme == .dark,
                                    fontSize: 11,
                                    isStreaming: false
                                )
                                Text(highlighted)
                                    .font(AgentTheme.mono(11))
                                    .lineSpacing(2)
                                    .lineLimit(14)
                                    .frame(maxWidth: 380, alignment: .leading)
                                    .padding(6)
                                    .background(AgentTheme.codeBackground, in: RoundedRectangle(cornerRadius: 4))
                            } else if snippet.isBinary {
                                Text("Binary file · \(size.map(AgentComposerItem.formatByteSize) ?? "")")
                                    .font(AgentTheme.mono(11))
                                    .foregroundStyle(AgentTheme.fgDim)
                            } else if let err = snippet.error {
                                Text(err)
                                    .font(AgentTheme.mono(11))
                                    .foregroundStyle(AgentTheme.red)
                            }
                        } else {
                            Text(item.isUploading ? "◌ Uploading file…" : "Loading snippet…")
                                .font(AgentTheme.mono(11))
                                .foregroundStyle(AgentTheme.fgDim)
                        }
                    }
                    .task(id: "\(nodeId)::\(path)") {
                        if !path.isEmpty {
                            AgentAttachmentPreviewCache.shared.loadFileSnippetIfNeeded(
                                nodeId: nodeId,
                                path: path,
                                store: store
                            )
                        }
                    }

                    if !hintText.isEmpty {
                        Text(hintText)
                            .font(AgentTheme.mono(10))
                            .foregroundStyle(AgentTheme.fgMuted)
                    }

                case .pastedText(let index, let content):
                    let totalLines = AgentComposerItem.lineCount(of: content)
                    let preview = AgentComposerItem.firstLines(of: content, maxLines: 14).lines.joined(separator: "\n")
                    HStack(spacing: 6) {
                        Text("Pasted text #\(index)")
                            .font(AgentTheme.mono(11, weight: .semibold))
                            .foregroundStyle(AgentTheme.claudeWarm)
                        Text("\(totalLines) lines · \(AgentComposerItem.formatByteSize(Int64(content.utf8.count)))")
                            .font(AgentTheme.mono(10.5))
                            .foregroundStyle(AgentTheme.fgDim)
                    }
                    Text(preview)
                        .font(AgentTheme.mono(11))
                        .foregroundStyle(AgentTheme.fgSoft)
                        .lineSpacing(2)
                        .lineLimit(14)
                        .frame(maxWidth: 380, alignment: .leading)
                        .padding(6)
                        .background(AgentTheme.codeBackground, in: RoundedRectangle(cornerRadius: 4))
                    if !hintText.isEmpty {
                        Text(hintText)
                            .font(AgentTheme.mono(10))
                            .foregroundStyle(AgentTheme.fgMuted)
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: maxWidth, alignment: .leading)
        .background(AgentTheme.panelBackground, in: RoundedRectangle(cornerRadius: 7))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(AgentTheme.hairlineStrong, lineWidth: 1)
        )
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.14), radius: 10, y: 4)
        .allowsHitTesting(false)
    }
}

// MARK: - Inline Expandable Token Inspector Drawer (Opened When Clicking an Inline Token)

struct AgentTokenExpandedInspector: View {
    let item: AgentComposerItem
    let nodeId: String
    let cwd: String?
    let store: FleetStore
    let allowInlineUnpack: Bool
    let allowRemove: Bool
    let onInlineUnpack: () -> Void
    let onOpenFile: (String, Int?) -> Void
    let onRemove: () -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.agentIsCompact) private var isCompact

    var body: some View {
        let maxPanelH: CGFloat = isCompact ? 170 : 215
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Text(headerTitle)
                    .font(AgentTheme.mono(11, weight: .semibold))
                    .foregroundStyle(AgentTheme.fg)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let meta = headerMeta {
                    Text(meta)
                        .font(AgentTheme.mono(10.5))
                        .foregroundStyle(AgentTheme.fgDim)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                switch item.kind {
                case .pastedText(_, let content):
                    if allowInlineUnpack {
                        Button(action: onInlineUnpack) {
                            Text("inline")
                                .font(AgentTheme.mono(10.5, weight: .medium))
                                .foregroundStyle(AgentTheme.accent)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 3)
                                        .stroke(AgentTheme.accent.opacity(0.45), lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                        .help("Unpack pasted text directly into the input box to edit")
                    }

                    Button {
                        AgentPasteboard.copy(content)
                    } label: {
                        Text("copy")
                            .font(AgentTheme.mono(10.5))
                            .foregroundStyle(AgentTheme.fgDim)
                    }
                    .buttonStyle(.plain)

                case .file(let path, _, _, _):
                    if !path.isEmpty {
                        Button {
                            onOpenFile(path, nil)
                        } label: {
                            Text("open ↗")
                                .font(AgentTheme.mono(10.5, weight: .medium))
                                .foregroundStyle(AgentTheme.accent)
                        }
                        .buttonStyle(.plain)
                    }

                case .image(let path, _, _, _, _, _, _, _):
                    if !path.isEmpty {
                        Button {
                            onOpenFile(path, nil)
                        } label: {
                            Text("open ↗")
                                .font(AgentTheme.mono(10.5, weight: .medium))
                                .foregroundStyle(AgentTheme.accent)
                        }
                        .buttonStyle(.plain)
                    }
                }

                if allowRemove {
                    Button(action: onRemove) {
                        Text("remove")
                            .font(AgentTheme.mono(10.5))
                            .foregroundStyle(AgentTheme.red.opacity(0.9))
                    }
                    .buttonStyle(.plain)
                }

                Button(action: onDismiss) {
                    Text("✕")
                        .font(AgentTheme.mono(11, weight: .semibold))
                        .foregroundStyle(AgentTheme.fgDim)
                        .padding(.leading, 2)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(AgentTheme.userStripBackground.opacity(0.7))

            Rectangle()
                .fill(AgentTheme.hairline)
                .frame(height: 1)

            inspectorBody(maxHeight: maxPanelH)
        }
        .background(AgentTheme.panelBackground, in: RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(AgentTheme.hairlineStrong, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func inspectorBody(maxHeight: CGFloat) -> some View {
        if let uploadErr = item.uploadError {
            Text("Upload failed: \(uploadErr)")
                .font(AgentTheme.mono(11.5))
                .foregroundStyle(AgentTheme.red)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
        } else {
            switch item.kind {
            case .pastedText(_, let content):
                let totalLines = AgentComposerItem.lineCount(of: content)
                let extracted = AgentComposerItem.firstLines(of: content, maxLines: 200)
                let textBlock = VStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(extracted.lines.enumerated()), id: \.offset) { idx, line in
                        HStack(alignment: .top, spacing: 8) {
                            Text("\(idx + 1)")
                                .font(AgentTheme.mono(10.5))
                                .foregroundStyle(AgentTheme.fgMuted)
                                .frame(minWidth: 22, alignment: .trailing)
                            Text(line.isEmpty ? " " : line)
                                .font(AgentTheme.mono(11.5))
                                .foregroundStyle(AgentTheme.fgSoft)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    if extracted.hasMore {
                        Text("… \(max(1, totalLines - extracted.lines.count)) more lines (all \(totalLines) lines)")
                            .font(AgentTheme.mono(10.5))
                            .foregroundStyle(AgentTheme.fgMuted)
                            .padding(.top, 3)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)

                ViewThatFits(in: .vertical) {
                    textBlock
                    ScrollView(.vertical, showsIndicators: true) {
                        textBlock
                    }
                    .frame(height: maxHeight)
                }
                .frame(maxHeight: maxHeight)

            case .image(let path, _, _, let localPreviewPath, let thumbData, _, _, _):
                let cached = path.isEmpty ? nil : AgentAttachmentPreviewCache.shared.imagePreview(for: nodeId, path: path)
                let effectiveData: Data? = {
                    if let thumbData { return thumbData }
                    if case .thumbnail(let d) = cached { return d }
                    return nil
                }()
                Group {
                    if let img = AgentPlatformImage.swiftUIImage(from: effectiveData) {
                        img
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: .infinity, maxHeight: maxHeight)
                            .padding(8)
                    } else if case .unavailable(let note) = cached {
                        HStack(spacing: 8) {
                            Text("▣ \(note)")
                                .font(AgentTheme.mono(11.5))
                                .foregroundStyle(AgentTheme.fgDim)
                            Spacer()
                        }
                        .padding(10)
                    } else {
                        HStack(spacing: 8) {
                            Text(item.isUploading ? "◌ Uploading image…" : "▣ Image preview loading…")
                                .font(AgentTheme.mono(11.5))
                                .foregroundStyle(AgentTheme.fgDim)
                            Spacer()
                        }
                        .padding(10)
                    }
                }
                .task(id: "\(nodeId)::\(path)") {
                    if thumbData == nil && !path.isEmpty {
                        AgentAttachmentPreviewCache.shared.loadImageThumbnailIfNeeded(
                            nodeId: nodeId,
                            path: path,
                            localPreviewPath: localPreviewPath,
                            store: store
                        )
                    }
                }

            case .file(let path, let displayName, _, _):
                let snippet = path.isEmpty ? nil : AgentAttachmentPreviewCache.shared.snippet(for: nodeId, path: path)
                Group {
                    if let snippet {
                        if let err = snippet.error {
                            Text(err)
                                .font(AgentTheme.mono(11.5))
                                .foregroundStyle(AgentTheme.red)
                                .padding(10)
                        } else if snippet.isBinary {
                            Text("Binary file · \(snippet.byteSize.map(AgentComposerItem.formatByteSize) ?? "")")
                                .font(AgentTheme.mono(11.5))
                                .foregroundStyle(AgentTheme.fgDim)
                                .padding(10)
                        } else if let text = snippet.text {
                            let ext = (displayName as NSString).pathExtension
                            let highlighted = AgentRenderCache.shared.highlightedCode(
                                code: text,
                                language: ext,
                                isDark: colorScheme == .dark,
                                fontSize: 11.5,
                                isStreaming: false
                            )
                            let codeBlock = VStack(alignment: .leading, spacing: 3) {
                                Text(highlighted)
                                    .font(AgentTheme.mono(11.5))
                                    .lineSpacing(2)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                if snippet.truncated {
                                    Text("… truncated preview (click open ↗ for full file)")
                                        .font(AgentTheme.mono(10.5))
                                        .foregroundStyle(AgentTheme.fgMuted)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)

                            ViewThatFits(in: .vertical) {
                                codeBlock
                                ScrollView(.vertical, showsIndicators: true) {
                                    codeBlock
                                }
                                .frame(height: maxHeight)
                            }
                            .frame(maxHeight: maxHeight)
                        }
                    } else {
                        Text(item.isUploading ? "◌ Uploading file…" : "Loading preview…")
                            .font(AgentTheme.mono(11.5))
                            .foregroundStyle(AgentTheme.fgDim)
                            .padding(10)
                    }
                }
                .task(id: "\(nodeId)::\(path)") {
                    if !path.isEmpty {
                        AgentAttachmentPreviewCache.shared.loadFileSnippetIfNeeded(
                            nodeId: nodeId,
                            path: path,
                            store: store
                        )
                    }
                }
            }
        }
    }

    private var headerTitle: String {
        switch item.kind {
        case .file(let path, let displayName, _, _):
            return path.isEmpty ? displayName : AgentFormatters.displayRelativePath(path, cwd: cwd)
        case .image(_, let displayName, _, _, _, _, _, _):
            return displayName
        case .pastedText(let index, _):
            return "Pasted text #\(index)"
        }
    }

    private var headerMeta: String? {
        switch item.kind {
        case .file(_, _, let size, _):
            return size.map(AgentComposerItem.formatByteSize)
        case .image(_, _, _, _, _, let w, let h, let size):
            var parts: [String] = []
            if let w, let h, w > 0, h > 0 { parts.append("\(w)×\(h)") }
            if let size, size > 0 { parts.append(AgentComposerItem.formatByteSize(size)) }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        case .pastedText(_, let content):
            let lines = AgentComposerItem.lineCount(of: content)
            let bytes = AgentComposerItem.formatByteSize(Int64(content.utf8.count))
            return "\(lines) lines · \(bytes)"
        }
    }
}

// MARK: - iOS Compact Touch Strip for Inline Tokens (macOS renders tokens inline in TextKit!)

#if !os(macOS)
struct AgentIOSInlineTokensStrip: View {
    let items: [AgentComposerItem]
    let expandedItemId: UUID?
    let onTapItem: (AgentComposerItem) -> Void
    let onRemoveItem: (UUID) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(items) { item in
                    let isExpanded = expandedItemId == item.id
                    let accent: Color = item.uploadError != nil
                        ? AgentTheme.red
                        : (item.isImage ? AgentTheme.teal : (item.isFile ? AgentTheme.accent : AgentTheme.claudeWarm))
                    HStack(spacing: 4) {
                        Button {
                            onTapItem(item)
                        } label: {
                            Text(item.inlinePillLabel)
                                .font(AgentTheme.mono(11, weight: .medium))
                                .foregroundStyle(item.uploadError != nil ? AgentTheme.red : AgentTheme.fg)
                                .lineLimit(1)
                        }
                        .buttonStyle(.plain)

                        Button {
                            onRemoveItem(item.id)
                        } label: {
                            Text("×")
                                .font(AgentTheme.mono(12, weight: .bold))
                                .foregroundStyle(AgentTheme.fgDim)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(isExpanded ? accent.opacity(0.16) : AgentTheme.codeBackground, in: RoundedRectangle(cornerRadius: 4))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(isExpanded ? accent : AgentTheme.hairlineStrong, lineWidth: 1)
                    )
                }
            }
        }
    }
}
#endif

// MARK: - macOS Native TextKit 1 Inline Token Pill (`NSTextAttachment` + Custom Cell)

#if os(macOS)
final class AgentInlineTokenAttachment: NSTextAttachment {
    let tokenId: UUID
    var item: AgentComposerItem {
        didSet {
            tokenCell.update(item: item, isDark: isDark)
        }
    }
    var isDark: Bool {
        didSet {
            if isDark != oldValue {
                tokenCell.update(item: item, isDark: isDark)
            }
        }
    }
    var isHovered: Bool {
        get { tokenCell.isHovered }
        set { tokenCell.isHovered = newValue }
    }

    let tokenCell: AgentInlineTokenAttachmentCell

    init(item: AgentComposerItem, isDark: Bool) {
        self.tokenId = item.id
        self.item = item
        self.isDark = isDark
        self.tokenCell = AgentInlineTokenAttachmentCell(item: item, isDark: isDark)
        super.init(data: nil, ofType: nil)
        self.attachmentCell = tokenCell
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

final class AgentInlineTokenAttachmentCell: NSTextAttachmentCell {
    private var item: AgentComposerItem
    private var isDark: Bool
    var isHovered: Bool = false
    private var cachedThumbNSImage: NSImage?
    private var cachedThumbDataCount: Int = 0
    private var cachedLabel: String = ""
    private var cachedWidth: CGFloat = 60

    private static let pillFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .medium)
    private static let pillHeight: CGFloat = 18.0
    private static let thumbSize: CGFloat = 12.0

    init(item: AgentComposerItem, isDark: Bool) {
        self.item = item
        self.isDark = isDark
        super.init(textCell: "")
        refreshMetrics()
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(item: AgentComposerItem, isDark: Bool) {
        self.item = item
        self.isDark = isDark
        refreshMetrics()
    }

    private func refreshMetrics() {
        let baseLabel = item.inlinePillLabel
        if item.isUploading {
            cachedLabel = "◌ \(baseLabel)"
        } else if item.uploadError != nil {
            cachedLabel = "✕ \(baseLabel)"
        } else {
            cachedLabel = baseLabel
        }

        if case .image(_, _, _, _, let thumbData, _, _, _) = item.kind,
           let thumbData, !thumbData.isEmpty {
            if cachedThumbNSImage == nil || cachedThumbDataCount != thumbData.count {
                cachedThumbNSImage = NSImage(data: thumbData)
                cachedThumbDataCount = thumbData.count
            }
        } else {
            cachedThumbNSImage = nil
            cachedThumbDataCount = 0
        }

        let attrs: [NSAttributedString.Key: Any] = [.font: Self.pillFont]
        let textW = ceil((cachedLabel as NSString).size(withAttributes: attrs).width)
        let showThumb = (cachedThumbNSImage != nil && !item.isUploading && item.uploadError == nil)
        let leadingExtra: CGFloat = showThumb ? (Self.thumbSize + 5) : 0
        cachedWidth = min(max(textW + leadingExtra + 12, 34), 320)
    }

    override func cellSize() -> NSSize {
        NSSize(width: cachedWidth, height: Self.pillHeight)
    }

    override func cellBaselineOffset() -> NSPoint {
        NSPoint(x: 0, y: -3.5)
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {
        let rect = cellFrame.insetBy(dx: 1, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4)

        let (fillColor, strokeColor, fgColor) = paletteColors()
        fillColor.setFill()
        path.fill()
        strokeColor.setStroke()
        path.lineWidth = isHovered ? 1.25 : 0.9
        path.stroke()

        var x = rect.minX + 5.5
        if let thumb = cachedThumbNSImage, !item.isUploading, item.uploadError == nil {
            let thumbRect = NSRect(
                x: x,
                y: rect.midY - Self.thumbSize / 2.0,
                width: Self.thumbSize,
                height: Self.thumbSize
            )
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: thumbRect, xRadius: 2, yRadius: 2).addClip()
            thumb.draw(in: thumbRect, from: .zero, operation: .sourceOver, fraction: 1.0, respectFlipped: true, hints: nil)
            NSGraphicsContext.restoreGraphicsState()
            x += Self.thumbSize + 4.5
        }

        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingMiddle
        let attrs: [NSAttributedString.Key: Any] = [
            .font: Self.pillFont,
            .foregroundColor: fgColor,
            .paragraphStyle: para,
        ]
        let labelSize = (cachedLabel as NSString).size(withAttributes: attrs)
        let textRect = NSRect(
            x: x,
            y: rect.midY - labelSize.height / 2.0,
            width: max(0, rect.maxX - x - 5),
            height: labelSize.height
        )
        (cachedLabel as NSString).draw(in: textRect, withAttributes: attrs)
    }

    private func paletteColors() -> (NSColor, NSColor, NSColor) {
        if item.uploadError != nil {
            let red = isDark
                ? NSColor(srgbRed: 0xF8 / 255.0, green: 0x71 / 255.0, blue: 0x71 / 255.0, alpha: 1)
                : NSColor(srgbRed: 0xDC / 255.0, green: 0x26 / 255.0, blue: 0x26 / 255.0, alpha: 1)
            return (red.withAlphaComponent(isHovered ? 0.24 : 0.14), red.withAlphaComponent(isHovered ? 0.85 : 0.55), red)
        }
        let accent: NSColor
        switch item.kind {
        case .image:
            accent = isDark
                ? NSColor(srgbRed: 0x38 / 255.0, green: 0xBD / 255.0, blue: 0xF8 / 255.0, alpha: 1)
                : NSColor(srgbRed: 0x02 / 255.0, green: 0x84 / 255.0, blue: 0xC7 / 255.0, alpha: 1)
        case .file:
            accent = isDark
                ? NSColor(srgbRed: 0x7C / 255.0, green: 0xC4 / 255.0, blue: 0xFA / 255.0, alpha: 1)
                : NSColor(srgbRed: 0x09 / 255.0, green: 0x69 / 255.0, blue: 0xDA / 255.0, alpha: 1)
        case .pastedText:
            accent = isDark
                ? NSColor(srgbRed: 0xE0 / 255.0, green: 0x7A / 255.0, blue: 0x5F / 255.0, alpha: 1)
                : NSColor(srgbRed: 0xC2 / 255.0, green: 0x55 / 255.0, blue: 0x2D / 255.0, alpha: 1)
        }
        let fg = isDark
            ? NSColor(srgbRed: 0xF3 / 255.0, green: 0xF5 / 255.0, blue: 0xF9 / 255.0, alpha: 1)
            : NSColor(srgbRed: 0x11 / 255.0, green: 0x13 / 255.0, blue: 0x17 / 255.0, alpha: 1)
        return (
            accent.withAlphaComponent(isHovered ? 0.24 : 0.14),
            accent.withAlphaComponent(isHovered ? 0.85 : 0.45),
            fg
        )
    }
}
#endif

// MARK: - @file Mention Autocomplete (Claude Code Style)

struct AgentFileMentionCandidate: Identifiable, Equatable {
    var id: String { fullPath }
    let name: String
    let fullPath: String
    let isDirectory: Bool
    let sizeBytes: Int64?
}

enum AgentFileMentionParser {
    /// Extracts an active trailing `@query` token when `@` is at start of draft or after whitespace
    /// or an inline token sentinel, and contains no whitespace or sentinels.
    static func activeQuery(in draft: String) -> (range: Range<String.Index>, query: String)? {
        guard !draft.isEmpty else { return nil }
        guard let atIdx = draft.lastIndex(of: "@") else { return nil }
        if atIdx > draft.startIndex {
            let prev = draft[draft.index(before: atIdx)]
            guard prev.isWhitespace || prev == AgentInlineDraftCodec.sentinelEnd else { return nil }
        }
        let afterAt = draft.index(after: atIdx)
        let tail = draft[afterAt...]
        guard !tail.contains(where: {
            $0.isWhitespace || $0 == AgentInlineDraftCodec.sentinelStart || $0 == AgentInlineDraftCodec.sentinelEnd
        }) else { return nil }
        return (atIdx..<draft.endIndex, String(tail))
    }

    static func splitDirectoryAndFilter(query: String, cwd: String?) -> (dirPath: String, filter: String, relativePrefix: String) {
        let base = (cwd?.isEmpty == false) ? cwd! : "."
        if let slash = query.lastIndex(of: "/") {
            let relDir = String(query[...slash])
            let filter = String(query[query.index(after: slash)...])
            let trimmedRel = relDir.hasSuffix("/") ? String(relDir.dropLast()) : relDir
            let resolved: String
            if relDir.hasPrefix("/") || relDir.hasPrefix("~") {
                resolved = trimmedRel.isEmpty ? "/" : trimmedRel
            } else {
                resolved = AgentFormatters.resolveFilePath(trimmedRel, relativeTo: base)
            }
            return (resolved, filter, relDir)
        }
        return (base, query, "")
    }
}
