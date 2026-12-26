import Foundation
import NyaCore
import PDFKit

/// Unified item descriptor fed to `PreviewSession` from either `FileBrowserModel` or terminal link clicks.
public struct PreviewItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let nodeId: String
    public let path: String
    public let name: String
    public let iconKind: FileIconKind
    public let category: FileCategory
    public let size: UInt64
    public let modifiedUnix: Int64
    public let mode: UInt32
    public let symlinkTarget: String?

    public var isDirectory: Bool { iconKind == .folder }
    public var modifiedDate: Date? {
        modifiedUnix > 0 ? Date(timeIntervalSince1970: TimeInterval(modifiedUnix)) : nil
    }
    public var parentDirectory: String {
        Self.lexicalParentDirectory(of: path)
    }
    public var fileExtension: String {
        (name as NSString).pathExtension.lowercased()
    }

    /// Pure lexical POSIX parent directory (never hits local filesystem or local CWD for remote `~/` paths).
    public static func lexicalParentDirectory(of rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "/" }
        var s = trimmed
        while s.count > 1 && s.hasSuffix("/") {
            s.removeLast()
        }
        if s == "/" { return "/" }
        if s == "~" { return "~" }
        guard let lastSlash = s.lastIndex(of: "/") else {
            return "."
        }
        if lastSlash == s.startIndex {
            return "/"
        }
        return String(s[..<lastSlash])
    }

    /// Pure lexical POSIX last path component (avoids `URL(fileURLWithPath:)` CWD/stat side effects).
    public static func lexicalLastPathComponent(of rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var s = trimmed
        while s.count > 1 && s.hasSuffix("/") {
            s.removeLast()
        }
        if s == "/" || s == "~" { return s }
        if let lastSlash = s.lastIndex(of: "/") {
            return String(s[s.index(after: lastSlash)...])
        }
        return s
    }
    public var transferRef: FileTransferRef {
        FileTransferRef(
            nodeId: nodeId,
            path: path,
            name: name,
            isDirectory: isDirectory,
            size: size,
            modifiedUnix: modifiedUnix
        )
    }

    public init(nodeId: String, row: FileRowItem) {
        self.id = "\(nodeId)::\(row.path)"
        self.nodeId = nodeId
        self.path = row.path
        self.name = row.name
        self.iconKind = row.iconKind
        self.category = row.category
        self.size = row.size
        self.modifiedUnix = row.modifiedUnix
        self.mode = row.mode
        self.symlinkTarget = row.symlinkTarget
    }

    public init(
        nodeId: String,
        path: String,
        name: String? = nil,
        iconKind: FileIconKind = .file,
        size: UInt64 = 0,
        modifiedUnix: Int64 = 0,
        mode: UInt32 = 0,
        symlinkTarget: String? = nil
    ) {
        let resolvedName = name ?? Self.lexicalLastPathComponent(of: path)
        self.id = "\(nodeId)::\(path)"
        self.nodeId = nodeId
        self.path = path
        self.name = resolvedName
        self.iconKind = iconKind
        self.category = FileClassification.classify(name: resolvedName, isDirectory: iconKind == .folder)
        self.size = size
        self.modifiedUnix = modifiedUnix
        self.mode = mode
        self.symlinkTarget = symlinkTarget
    }
}

public enum DocumentDisplayMode: String, CaseIterable, Sendable {
    case rendered
    case source
}

public typealias MarkdownDisplayMode = DocumentDisplayMode

public enum DocumentRenderKind: String, Equatable, Sendable {
    case plain
    case markdown
    case html
}

public struct ImageMetadata: Equatable, Sendable {
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let dpiWidth: Int?
    public let colorModel: String?
    public let colorProfile: String?
    public let bitDepth: Int?
    public let hasAlpha: Bool
    public let formatName: String
    public let frameCount: Int
    public let fileSize: UInt64
    public let exifFields: [(label: String, value: String)]

    public var dimensionsText: String {
        guard pixelWidth > 0, pixelHeight > 0 else { return "Vector" }
        return "\(pixelWidth) × \(pixelHeight)"
    }

    public var megapixelsText: String? {
        guard pixelWidth > 0, pixelHeight > 0 else { return nil }
        let mp = Double(pixelWidth * pixelHeight) / 1_000_000.0
        if mp >= 0.1 {
            return String(format: "%.2f MP", mp)
        }
        return nil
    }

    public var isAnimated: Bool {
        frameCount > 1
    }

    public static func == (lhs: ImageMetadata, rhs: ImageMetadata) -> Bool {
        lhs.pixelWidth == rhs.pixelWidth
            && lhs.pixelHeight == rhs.pixelHeight
            && lhs.dpiWidth == rhs.dpiWidth
            && lhs.colorModel == rhs.colorModel
            && lhs.colorProfile == rhs.colorProfile
            && lhs.bitDepth == rhs.bitDepth
            && lhs.hasAlpha == rhs.hasAlpha
            && lhs.formatName == rhs.formatName
            && lhs.frameCount == rhs.frameCount
            && lhs.fileSize == rhs.fileSize
            && lhs.exifFields.count == rhs.exifFields.count
    }
}

public struct ImagePreviewContent: Equatable, Sendable {
    public let localURL: URL
    public let isSVG: Bool
    public let metadata: ImageMetadata
}

public struct TextPreviewContent: Equatable, Sendable {
    public let contentID: UUID
    public let text: String
    public let fileExtension: String
    public let language: String
    public let lineCount: Int
    public let characterCount: Int
    public let totalSize: UInt64
    public let isTruncated: Bool
    public let renderKind: DocumentRenderKind
    public let highlightLine: Int?
    public let formattedText: String?
    public let formattedLineCount: Int?
    public let defaultToFormatted: Bool

    public var isMarkdown: Bool { renderKind == .markdown }
    public var isHTML: Bool { renderKind == .html }
    public var supportsRenderedMode: Bool { renderKind != .plain }
    public var canFormatJSON: Bool { formattedText != nil }

    public func displayedText(formatted: Bool) -> String {
        if formatted, let formattedText {
            return formattedText
        }
        return text
    }

    public func displayedLineCount(formatted: Bool) -> Int {
        if formatted, let formattedLineCount {
            return formattedLineCount
        }
        return lineCount
    }

    public init(
        text: String,
        fileExtension: String,
        language: String,
        lineCount: Int,
        characterCount: Int,
        totalSize: UInt64,
        isTruncated: Bool,
        renderKind: DocumentRenderKind = .plain,
        highlightLine: Int? = nil,
        formattedText: String? = nil,
        formattedLineCount: Int? = nil,
        defaultToFormatted: Bool = false
    ) {
        self.contentID = UUID()
        self.text = text
        self.fileExtension = fileExtension
        self.language = language
        self.lineCount = lineCount
        self.characterCount = characterCount
        self.totalSize = totalSize
        self.isTruncated = isTruncated
        self.renderKind = renderKind
        self.highlightLine = highlightLine
        self.formattedText = formattedText
        self.formattedLineCount = formattedLineCount
        self.defaultToFormatted = defaultToFormatted
    }

    public static func == (lhs: TextPreviewContent, rhs: TextPreviewContent) -> Bool {
        if lhs.contentID == rhs.contentID { return true }
        return lhs.fileExtension == rhs.fileExtension
            && lhs.language == rhs.language
            && lhs.lineCount == rhs.lineCount
            && lhs.characterCount == rhs.characterCount
            && lhs.totalSize == rhs.totalSize
            && lhs.isTruncated == rhs.isTruncated
            && lhs.renderKind == rhs.renderKind
            && lhs.highlightLine == rhs.highlightLine
            && lhs.formattedLineCount == rhs.formattedLineCount
            && lhs.defaultToFormatted == rhs.defaultToFormatted
            && lhs.text == rhs.text
            && lhs.formattedText == rhs.formattedText
    }
}

public enum MediaSource: Equatable, Sendable {
    case localFile(URL)
    case remoteStream(nodeId: String, path: String, fileName: String, totalSize: UInt64)
}

public struct MediaMetadata: Equatable, Sendable {
    public let durationSeconds: Double
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let frameRate: Double?
    public let hasVideo: Bool
    public let hasAudio: Bool

    public var resolutionText: String? {
        guard pixelWidth > 0, pixelHeight > 0 else { return nil }
        return "\(pixelWidth) × \(pixelHeight)"
    }

    public var durationText: String {
        guard durationSeconds.isFinite && durationSeconds >= 0 else { return "--:--" }
        let total = Int(durationSeconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }
}

public struct MediaPreviewContent: Equatable, Sendable {
    public let source: MediaSource
    public let isAudioOnly: Bool
    public var metadata: MediaMetadata?
}

/// Thread-safe reference wrapper allowing a background-parsed `PDFDocument` to travel across
/// concurrency domains into `PDFPreviewPane` without re-parsing the PDF on the main thread.
public final class SendablePDFDocumentBox: @unchecked Sendable {
    public let document: PDFDocument

    public init(_ document: PDFDocument) {
        self.document = document
    }
}

public struct PDFPreviewContent: Equatable, Sendable {
    public let localURL: URL
    public let pageCount: Int
    public let isLocked: Bool
    public let documentBox: SendablePDFDocumentBox?

    public init(
        localURL: URL,
        pageCount: Int,
        isLocked: Bool = false,
        documentBox: SendablePDFDocumentBox? = nil
    ) {
        self.localURL = localURL
        self.pageCount = pageCount
        self.isLocked = isLocked
        self.documentBox = documentBox
    }

    public static func == (lhs: PDFPreviewContent, rhs: PDFPreviewContent) -> Bool {
        lhs.localURL == rhs.localURL
            && lhs.pageCount == rhs.pageCount
            && lhs.isLocked == rhs.isLocked
            && lhs.documentBox?.document === rhs.documentBox?.document
    }
}

public struct BinaryPreviewContent: Equatable, Sendable {
    public let sampleBytes: Data
    public let totalSize: UInt64
    public let canTryText: Bool
}

public enum PreviewContentState: Equatable, Sendable {
    case idle
    case loading(String)
    case image(ImagePreviewContent)
    case text(TextPreviewContent)
    case media(MediaPreviewContent)
    case pdf(PDFPreviewContent)
    case binary(BinaryPreviewContent)
    case folderInfo
    case error(String)
}

/// Interactive image viewport transform state (zoom, pan, rotate, flip).
public struct ImageTransformState: Equatable, Sendable {
    public var scale: CGFloat = 1.0
    public var isFitMode: Bool = true
    /// Last computed fit-to-window scale reported by the canvas so `+`/`-` zoom from Fit mode scales smoothly.
    public var fitScale: CGFloat = 1.0
    /// Multiples of 90° clockwise (can be negative or positive for continuous spring animation).
    public var rotationSteps: Int = 0
    public var flippedHorizontally: Bool = false
    public var offset: CGSize = .zero

    public static let minScale: CGFloat = 0.1
    public static let maxScale: CGFloat = 16.0

    public init() {}

    public var isDefaultView: Bool {
        isFitMode && rotationSteps == 0 && !flippedHorizontally && offset == .zero
    }

    public var rotationDegrees: Double {
        Double(rotationSteps) * 90.0
    }

    public var normalizedRotationDegrees: Int {
        let mod = ((rotationSteps % 4) + 4) % 4
        return mod * 90
    }

    public var isQuarterTurnRotated: Bool {
        abs(rotationSteps) % 2 == 1
    }

    public mutating func zoom(by factor: CGFloat) {
        let base = isFitMode ? fitScale : scale
        isFitMode = false
        scale = min(max(base * factor, Self.minScale), Self.maxScale)
    }

    public mutating func setScale(_ next: CGFloat) {
        isFitMode = false
        scale = min(max(next, Self.minScale), Self.maxScale)
        if scale <= 1.0 {
            offset = .zero
        }
    }

    public mutating func fitToWindow() {
        isFitMode = true
        scale = 1.0
        offset = .zero
    }

    public mutating func rotateClockwise() {
        rotationSteps += 1
        offset = .zero
    }

    public mutating func rotateCounterClockwise() {
        rotationSteps -= 1
        offset = .zero
    }

    public mutating func toggleFlipHorizontal() {
        flippedHorizontally.toggle()
    }

    public mutating func resetAll() {
        scale = 1.0
        isFitMode = true
        rotationSteps = 0
        flippedHorizontally = false
        offset = .zero
    }
}
