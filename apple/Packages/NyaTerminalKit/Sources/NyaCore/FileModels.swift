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
    case code
    case plainText
    case video
    case audio
    case pdf
    case archive
    case binary

    public var isTextLike: Bool {
        switch self {
        case .markdown, .code, .plainText: return true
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

    public var isLocal: Bool {
        nodeId == "local"
    }

    public var category: FileCategory {
        FileClassification.classify(name: name, isDirectory: isDirectory)
    }

    public var fileExtension: String {
        (name as NSString).pathExtension.lowercased()
    }
}

/// Unified clipboard / drag-and-drop payload shared between File Manager and Terminal.
public enum ClipboardFilePayload: Sendable {
    /// Files or directories originating from any NyaTerminal node (local or remote).
    case nyaFiles([FileTransferRef])
    /// Local filesystem URLs from Finder or other macOS/iOS apps.
    case localURLs([URL])
    /// Raw PNG image bytes (e.g. screenshot or copied/dragged web image).
    case imageData(Data, fileName: String)

    public var itemCount: Int {
        switch self {
        case .nyaFiles(let refs): return refs.count
        case .localURLs(let urls): return urls.count
        case .imageData: return 1
        }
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
        "html", "htm", "xhtml", "css", "scss", "sass", "less", "vue", "svelte", "astro",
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
        case "md", "markdown", "mdown", "mkd", "mdx": return "Markdown"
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
    func uploadFile(nodeId: String, localPath: String, remotePath: String, policy: String) async throws -> CoreUploadResult
    func uploadBytes(nodeId: String, data: Data, fileName: String, remotePath: String, policy: String) async throws -> CoreUploadResult
    func downloadFile(nodeId: String, remotePath: String, localPath: String, trackTransfer: Bool) async throws -> UInt64

    /// Blocking, thread-safe directory listing that never hops through `@MainActor`.
    func listDirBlocking(nodeId: String, path: String) throws -> CoreListDirResult
    /// Blocking, thread-safe file download that never hops through `@MainActor`.
    func downloadFileBlocking(nodeId: String, remotePath: String, localPath: String, trackTransfer: Bool) throws -> UInt64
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
