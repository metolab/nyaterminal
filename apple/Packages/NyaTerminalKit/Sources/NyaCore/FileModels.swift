import Foundation
import UniformTypeIdentifiers

extension CoreFileEntry: @unchecked Sendable {}
extension CoreListDirResult: @unchecked Sendable {}
extension CoreReadFileResult: @unchecked Sendable {}
extension CoreUploadResult: @unchecked Sendable {}

/// Coarse semantic category driving both File Manager iconography/metadata and the Unified Preview engine.
public enum FileCategory: String, Sendable, Equatable, Hashable, CaseIterable {
    case directory
    case image
    case markdown
    case html
    case code
    case plainText
    case video
    case audio
    case pdf
    case archive
    case binary

    public var isTextLike: Bool {
        switch self {
        case .markdown, .html, .code, .plainText: return true
        default: return false
        }
    }

    public var isMedia: Bool {
        self == .video || self == .audio
    }
}

/// Cross-node file identity used uniformly by FileBrowser, Unified Preview, Clipboard, Drag & Drop, and Terminal Paste.
public struct FileTransferRef: Codable, Hashable, Sendable {
    public let nodeId: String
    public let path: String
    public let name: String
    public let isDirectory: Bool
    public let size: UInt64
    public let modifiedUnix: Int64

    public init(
        nodeId: String,
        path: String,
        name: String,
        isDirectory: Bool,
        size: UInt64 = 0,
        modifiedUnix: Int64 = 0
    ) {
        self.nodeId = nodeId
        self.path = path
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
        self.modifiedUnix = modifiedUnix
    }

    public var category: FileCategory {
        FileClassification.classify(name: name, isDirectory: isDirectory)
    }

    public var fileExtension: String {
        (name as NSString).pathExtension.lowercased()
    }
}

/// One in-memory file or image payload extracted from a clipboard or drag-and-drop operation.
public struct ClipboardDataItem: Sendable, Equatable {
    public let data: Data
    public let fileName: String
    public let isImage: Bool

    public init(data: Data, fileName: String, isImage: Bool = false) {
        self.data = data
        self.fileName = fileName
        self.isImage = isImage
    }
}

/// Unified clipboard / drag-and-drop payload shared between File Manager and Terminal.
public enum ClipboardFilePayload: Sendable {
    /// Files or directories originating from any NyaTerminal node (local or remote).
    case nyaFiles([FileTransferRef])
    /// Local filesystem URLs from Finder, iOS Files, or staged provider/promise exports.
    /// Any directories in `cleanupDirectories` are removed automatically once ingestion finishes.
    case localURLs([URL], cleanupDirectories: [URL] = [])
    /// One or more raw file/image byte payloads (e.g. copied photos, screenshots, or clipboard files).
    case dataItems([ClipboardDataItem])
    /// Heterogeneous batch preserving original item order across mixed clipboard items.
    case mixed([ClipboardFilePayload])

    /// Convenience factory for a single image payload.
    public static func imageData(_ data: Data, fileName: String) -> ClipboardFilePayload {
        .dataItems([ClipboardDataItem(data: data, fileName: fileName, isImage: true)])
    }

    public var itemCount: Int {
        switch self {
        case .nyaFiles(let refs): return refs.count
        case .localURLs(let urls, _): return urls.count
        case .dataItems(let items): return items.count
        case .mixed(let parts): return parts.reduce(0) { $0 + $1.itemCount }
        }
    }

    public var isEmpty: Bool {
        itemCount == 0
    }

    /// True when every item in the payload is an image (used for status/menu wording).
    public var isAllImages: Bool {
        guard !isEmpty else { return false }
        switch self {
        case .nyaFiles(let refs):
            return refs.allSatisfy { $0.category == .image }
        case .localURLs(let urls, _):
            return urls.allSatisfy {
                FileClassification.classify(name: $0.lastPathComponent, isDirectory: false) == .image
            }
        case .dataItems(let items):
            return items.allSatisfy(\.isImage)
        case .mixed(let parts):
            return parts.allSatisfy(\.isAllImages)
        }
    }

    /// Removes any temporary staging directories created while materializing async providers/promises.
    public func cleanupStagingDirectories() {
        switch self {
        case .nyaFiles, .dataItems:
            break
        case .localURLs(_, let dirs):
            for dir in dirs {
                try? FileManager.default.removeItem(at: dir)
            }
        case .mixed(let parts):
            for part in parts {
                part.cleanupStagingDirectories()
            }
        }
    }

    /// Combines an ordered list of sub-payloads, coalescing homogeneous cases cleanly.
    public static func combining(_ parts: [ClipboardFilePayload]) -> ClipboardFilePayload? {
        var flattened: [ClipboardFilePayload] = []
        for part in parts {
            switch part {
            case .mixed(let nested):
                flattened.append(contentsOf: nested.filter { !$0.isEmpty })
            default:
                if !part.isEmpty {
                    flattened.append(part)
                }
            }
        }
        guard !flattened.isEmpty else { return nil }
        if flattened.count == 1 { return flattened[0] }

        if flattened.allSatisfy({ if case .nyaFiles = $0 { return true }; return false }) {
            let allRefs = flattened.flatMap { part -> [FileTransferRef] in
                if case .nyaFiles(let refs) = part { return refs }
                return []
            }
            return .nyaFiles(allRefs)
        }
        if flattened.allSatisfy({ if case .localURLs = $0 { return true }; return false }) {
            var allURLs: [URL] = []
            var allDirs: [URL] = []
            var seenDirs = Set<URL>()
            for part in flattened {
                if case .localURLs(let urls, let dirs) = part {
                    allURLs.append(contentsOf: urls)
                    for d in dirs where seenDirs.insert(d).inserted {
                        allDirs.append(d)
                    }
                }
            }
            return .localURLs(allURLs, cleanupDirectories: allDirs)
        }
        if flattened.allSatisfy({ if case .dataItems = $0 { return true }; return false }) {
            let allItems = flattened.flatMap { part -> [ClipboardDataItem] in
                if case .dataItems(let items) = part { return items }
                return []
            }
            return .dataItems(allItems)
        }
        return .mixed(flattened)
    }
}

/// Shared, pure-Swift file type classifier (zero LaunchServices/UI hits on the hot path).
public enum FileClassification {
    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tif", "tiff",
        "bmp", "ico", "icns", "avif", "svg", "jp2", "jxl",
    ]

    private static let markdownExtensions: Set<String> = [
        "md", "markdown", "mdown", "mkd", "mkdn", "mdx",
    ]

    private static let htmlExtensions: Set<String> = [
        "html", "htm", "xhtml",
    ]

    private static let videoExtensions: Set<String> = [
        "mp4", "m4v", "mov", "webm", "mkv", "avi", "m2ts", "mts", "mpg", "mpeg", "ogv", "3gp",
    ]

    private static let audioExtensions: Set<String> = [
        "mp3", "m4a", "wav", "aac", "flac", "ogg", "opus", "aif", "aiff", "caf", "wma",
    ]

    private static let archiveExtensions: Set<String> = [
        "zip", "tar", "gz", "tgz", "bz2", "tbz2", "xz", "txz", "zst", "7z", "rar",
        "dmg", "pkg", "iso", "jar", "war", "whl", "deb", "rpm",
    ]

    private static let codeExtensions: Set<String> = [
        "rs", "swift", "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "pyi", "go",
        "c", "h", "cc", "cpp", "cxx", "hpp", "hxx", "m", "mm",
        "java", "kt", "kts", "scala", "sbt", "groovy", "gradle",
        "rb", "php", "lua", "zig", "nim", "v", "dart", "ex", "exs", "erl", "hrl",
        "hs", "ml", "mli", "fs", "fsx", "clj", "cljs", "lisp", "el", "scm",
        "r", "jl", "pl", "pm", "vim", "nix", "tf", "hcl", "cue", "dhall",
        "sh", "bash", "zsh", "fish", "ksh", "csh", "ps1", "bat", "cmd",
        "json", "jsonc", "json5", "jsonl", "ndjson", "yaml", "yml", "toml",
        "xml", "plist", "xcconfig", "pbxproj", "entitlements", "storyboard", "xib",
        "css", "scss", "sass", "less", "vue", "svelte", "astro",
        "sql", "graphql", "gql", "proto", "thrift", "avsc", "prisma",
        "cmake", "mk", "mak", "dockerfile", "containerfile", "diff", "patch",
        "asm", "s", "glsl", "metal", "wgsl", "hlsl", "tex", "bib",
    ]

    private static let plainTextExtensions: Set<String> = [
        "txt", "text", "log", "out", "err", "csv", "tsv", "ini", "cfg", "conf",
        "config", "env", "properties", "prop", "lock", "sum", "mod", "gitignore",
        "dockerignore", "editorconfig", "npmrc", "yarnrc", "nvmrc", "babelrc",
        "eslintrc", "prettierrc", "rst", "adoc", "org", "rtf", "srt", "vtt",
    ]

    private static let knownExtensionlessCode: Set<String> = [
        "makefile", "gnumakefile", "dockerfile", "containerfile", "justfile",
        "gemfile", "podfile", "rakefile", "brewfile", "fastfile", "appfile",
        "procfile", "vagrantfile", "cmakelists.txt", "build", "workspace",
        "pkgbuild", "jenkinsfile", "caddyfile",
    ]

    private static let knownExtensionlessText: Set<String> = [
        "readme", "license", "licence", "copying", "notice", "changelog",
        "authors", "contributors", "todo", "notes", "version", "hosts",
        "fstab", "passwd", "group", "profile", "bashrc", "zshrc",
    ]

    public static func classify(name: String, isDirectory: Bool) -> FileCategory {
        if isDirectory { return .directory }
        let lower = name.lowercased()
        let ext = (lower as NSString).pathExtension

        if ext.isEmpty {
            if knownExtensionlessCode.contains(lower) { return .code }
            if knownExtensionlessText.contains(lower) || lower.hasPrefix(".") { return .plainText }
            return .binary
        }

        if imageExtensions.contains(ext) { return .image }
        if markdownExtensions.contains(ext) { return .markdown }
        if htmlExtensions.contains(ext) { return .html }
        if ext == "pdf" { return .pdf }
        if videoExtensions.contains(ext) { return .video }
        if audioExtensions.contains(ext) { return .audio }
        if archiveExtensions.contains(ext) { return .archive }
        if codeExtensions.contains(ext) { return .code }
        if plainTextExtensions.contains(ext) { return .plainText }
        return .binary
    }

    public static func isSVG(name: String) -> Bool {
        (name as NSString).pathExtension.lowercased() == "svg"
    }

    public static func isAnimatedImageCandidate(name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return ext == "gif" || ext == "webp" || ext == "png" || ext == "apng"
    }

    /// Sniffs raw bytes to decide whether an unknown/extensionless file is safe to display as UTF-8 text.
    public static func detectTextContent(_ data: Data) -> Bool {
        if data.isEmpty { return true }
        let sampleCount = min(data.count, 8192)
        let sample = data.prefix(sampleCount)
        if sample.contains(0) { return false }

        // Trim up to 3 trailing bytes in case the sample cut a multi-byte UTF-8 sequence.
        for trim in 0...min(3, sampleCount) {
            let slice = sample.dropLast(trim)
            if String(data: slice, encoding: .utf8) != nil {
                // Reject binary payloads dominated by non-whitespace control chars.
                var controlCount = 0
                for byte in slice {
                    if byte < 0x20 && byte != 0x09 && byte != 0x0A && byte != 0x0D && byte != 0x0C && byte != 0x1B {
                        controlCount += 1
                    }
                }
                return Double(controlCount) / Double(max(slice.count, 1)) < 0.05
            }
        }
        return false
    }

    public static func languageDisplayName(for name: String) -> String {
        let lower = name.lowercased()
        let ext = (lower as NSString).pathExtension
        switch ext {
        case "rs": return "Rust"
        case "swift": return "Swift"
        case "ts": return "TypeScript"
        case "tsx": return "TSX"
        case "js", "mjs", "cjs": return "JavaScript"
        case "jsx": return "JSX"
        case "py", "pyi": return "Python"
        case "go": return "Go"
        case "c": return "C"
        case "h": return "C/C++ Header"
        case "cc", "cpp", "cxx", "hpp", "hxx": return "C++"
        case "m", "mm": return "Objective-C"
        case "java": return "Java"
        case "kt", "kts": return "Kotlin"
        case "rb": return "Ruby"
        case "php": return "PHP"
        case "lua": return "Lua"
        case "zig": return "Zig"
        case "sh", "bash": return "Shell"
        case "zsh": return "Zsh"
        case "fish": return "Fish"
        case "json", "jsonc", "json5": return "JSON"
        case "yaml", "yml": return "YAML"
        case "toml": return "TOML"
        case "xml", "plist": return "XML"
        case "html", "htm": return "HTML"
        case "css": return "CSS"
        case "scss", "sass": return "SCSS"
        case "sql": return "SQL"
        case "md", "markdown", "mdown", "mkd", "mkdn", "mdx": return "Markdown"
        case "diff", "patch": return "Diff"
        case "proto": return "Protobuf"
        case "graphql", "gql": return "GraphQL"
        case "dockerfile", "containerfile": return "Dockerfile"
        case "metal": return "Metal"
        case "txt", "log": return "Plain Text"
        default:
            if lower == "dockerfile" || lower == "containerfile" { return "Dockerfile" }
            if lower == "makefile" || lower == "gnumakefile" { return "Makefile" }
            return ext.isEmpty ? "Plain Text" : ext.uppercased()
        }
    }

    /// Resolves a reasonable `UTType` for file promises and media streaming.
    public static func utType(for name: String, isDirectory: Bool) -> UTType {
        if isDirectory { return .folder }
        let ext = (name as NSString).pathExtension
        if !ext.isEmpty, let ut = UTType(filenameExtension: ext) {
            return ut
        }
        return name.hasPrefix(".") ? .plainText : .data
    }
}

/// Thread-safe backend abstraction over `FleetStore` / Rust `nyaterminal-core` FFI.
/// Exposes both async Swift concurrency methods and blocking non-MainActor methods required
/// by synchronous AppKit callbacks (`NSPasteboardItemDataProvider`).
public protocol FileBackendProtocol: Sendable {
    func listDir(nodeId: String, path: String) async throws -> CoreListDirResult
    func readFileRange(nodeId: String, path: String, offset: UInt64, length: UInt32) async throws -> CoreReadFileResult
    func readFileRange(nodeId: String, path: String, offset: UInt64, length: UInt32, confinedRoot: String?) async throws -> CoreReadFileResult
    func createDir(nodeId: String, path: String) async throws
    func uploadFile(nodeId: String, localPath: String, remotePath: String, policy: String) async throws -> CoreUploadResult
    func uploadBytes(nodeId: String, data: Data, fileName: String, remotePath: String, policy: String) async throws -> CoreUploadResult
    func downloadFile(nodeId: String, remotePath: String, localPath: String, trackTransfer: Bool) async throws -> UInt64

    /// Blocking, thread-safe directory listing that never hops through `@MainActor`.
    func listDirBlocking(nodeId: String, path: String) throws -> CoreListDirResult
    /// Blocking, thread-safe file download that never hops through `@MainActor`.
    func downloadFileBlocking(nodeId: String, remotePath: String, localPath: String, trackTransfer: Bool) throws -> UInt64
}

public extension FileBackendProtocol {
    func readFileRange(
        nodeId: String,
        path: String,
        offset: UInt64,
        length: UInt32,
        confinedRoot: String?
    ) async throws -> CoreReadFileResult {
        try await readFileRange(nodeId: nodeId, path: path, offset: offset, length: length)
    }

    func createDir(nodeId: String, path: String) async throws {
        // Default no-op fallback for legacy mocks; concrete backends override with CreateDir RPC.
    }
}

public enum FileInfraError: LocalizedError, Sendable {
    case backendUnavailable
    case fileNotFound(String)
    case transferLimitExceeded(String)
    case invalidPath(String)
    case operationTimedOut(String)
    case imageEncodingFailed

    public var errorDescription: String? {
        switch self {
        case .backendUnavailable:
            return "File backend is unavailable"
        case .fileNotFound(let p):
            return "File not found: \(p)"
        case .transferLimitExceeded(let msg):
            return msg
        case .invalidPath(let p):
            return "Invalid path: \(p)"
        case .operationTimedOut(let msg):
            return msg
        case .imageEncodingFailed:
            return "Failed to encode image as PNG"
        }
    }
}
