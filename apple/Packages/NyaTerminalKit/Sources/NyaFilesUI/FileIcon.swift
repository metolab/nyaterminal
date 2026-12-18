import Foundation
import NyaCore
import SwiftUI
import UniformTypeIdentifiers

#if canImport(AppKit)
import AppKit
#endif

public enum FileIconKind: Hashable, Sendable {
    case folder, link, file, other

    public init(coreKind: String) {
        switch coreKind {
        case "directory": self = .folder
        case "symlink": self = .link
        case "file": self = .file
        default: self = .other
        }
    }
}

/// Native file icon: macOS Finder's real `NSWorkspace` icon by `UTType` (shared process-wide cache),
/// or Files-style tinted SF Symbol on iOS.
public struct FileIcon: View {
    private let name: String
    private let kind: FileIconKind

    public init(name: String, kind: FileIconKind) {
        self.name = name
        self.kind = kind
    }

    public var body: some View {
        #if canImport(AppKit)
        Image(nsImage: FileTypes.nsIcon(for: name, kind: kind))
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .accessibilityHidden(true)
        #else
        let look = FileTypes.symbol(of: name, kind: kind)
        Image(systemName: look.symbol)
            .resizable()
            .scaledToFit()
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(look.color)
            .accessibilityHidden(true)
        #endif
    }
}

public enum FileTypes {
    #if canImport(AppKit)
    @MainActor private static var iconCache: [String: NSImage] = [:]

    @MainActor
    public static func nsIcon(for name: String, kind: FileIconKind) -> NSImage {
        let ut = type(of: name, kind: kind)
        if let cached = iconCache[ut.identifier] {
            return cached
        }
        let img = NSWorkspace.shared.icon(for: ut)
        iconCache[ut.identifier] = img
        return img
    }
    #endif

    public static func type(of name: String, kind: FileIconKind) -> UTType {
        switch kind {
        case .folder: return .folder
        case .link: return .symbolicLink
        case .other: return .item
        case .file:
            let ext = (name as NSString).pathExtension
            guard !ext.isEmpty, let ut = UTType(filenameExtension: ext) else {
                return name.hasPrefix(".") ? .plainText : .data
            }
            return ut
        }
    }

    /// Returns `true` when double-clicking should open the inline syntax-highlighted Code Preview
    /// rather than native Quick Look (images, PDFs, audio, video, archives, binaries use Quick Look).
    public static func isLikelyTextFile(name: String, kind: FileIconKind) -> Bool {
        guard kind == .file || kind == .link else { return false }
        let lower = name.lowercased()
        let ext = (lower as NSString).pathExtension
        if ext.isEmpty {
            let knownNoExt: Set<String> = [
                "makefile", "dockerfile", "cargo.lock", "gemfile", "podfile", "rakefile",
                "readme", "license", "changelog", "justfile", "procfile", "brewfile",
            ]
            return lower.hasPrefix(".") || knownNoExt.contains(lower)
        }
        let knownTextExts: Set<String> = [
            "rs", "swift", "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "go", "c", "h", "cc",
            "cpp", "hpp", "m", "mm", "java", "kt", "kts", "rb", "php", "lua", "zig", "sh", "bash",
            "zsh", "fish", "json", "jsonc", "yaml", "yml", "toml", "ini", "cfg", "conf", "env",
            "xml", "plist", "html", "htm", "css", "scss", "less", "sql", "md", "markdown", "txt",
            "log", "csv", "tsv", "diff", "patch", "lock", "proto", "graphql", "tf", "hcl", "nix",
            "cmake", "gradle", "sbt", "ex", "exs", "erl", "hs", "ml", "mli", "r", "jl", "vim",
        ]
        if knownTextExts.contains(ext) {
            return true
        }
        let ut = type(of: name, kind: kind)
        if ut.conforms(to: .image) || ut.conforms(to: .movie) || ut.conforms(to: .audio)
            || ut.conforms(to: .pdf) || ut.conforms(to: .archive) || ut.conforms(to: .executable) {
            return false
        }
        return ut.conforms(to: .text) || ut.conforms(to: .sourceCode) || ut.conforms(to: .json) || ut.conforms(to: .xml)
    }

    public static func kindText(of name: String, kind: FileIconKind) -> String {
        type(of: name, kind: kind).localizedDescription ?? ""
    }

    public static func formatPermissions(_ mode: UInt32, kind: FileIconKind) -> String {
        let prefix: Character = switch kind {
        case .folder: "d"
        case .link: "l"
        default: "-"
        }
        let bits: [(UInt32, Character)] = [
            (0o400, "r"), (0o200, "w"), (0o100, "x"),
            (0o040, "r"), (0o020, "w"), (0o010, "x"),
            (0o004, "r"), (0o002, "w"), (0o001, "x"),
        ]
        var s = String(prefix)
        for (mask, ch) in bits {
            s.append((mode & mask) != 0 ? ch : "-")
        }
        return s
    }

    static func symbol(of name: String, kind: FileIconKind) -> (symbol: String, color: Color) {
        switch kind {
        case .folder: return ("folder.fill", Color(red: 0.35, green: 0.68, blue: 0.96))
        case .link: return ("arrowshape.turn.up.right.fill", .secondary)
        case .other: return ("questionmark.square.dashed", .secondary)
        case .file: return documentSymbol(type(of: name, kind: kind))
        }
    }

    private static let looks: [(UTType, String, Color)] = [
        (.image, "photo.fill", .teal),
        (.movie, "film.fill", .purple),
        (.audio, "waveform", .pink),
        (.pdf, "doc.richtext.fill", .red),
        (.archive, "doc.zipper", .brown),
        (.sourceCode, "chevron.left.forwardslash.chevron.right", .indigo),
        (.script, "terminal.fill", .gray),
        (.json, "curlybraces", .orange),
        (.text, "doc.text.fill", .gray),
        (.executable, "gearshape.fill", .gray),
    ]

    private static func documentSymbol(_ type: UTType) -> (symbol: String, color: Color) {
        for (parent, sym, color) in looks where type.conforms(to: parent) {
            return (sym, color)
        }
        return ("doc.fill", .gray)
    }
}
