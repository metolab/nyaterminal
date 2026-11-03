import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

/// What a file is, for its icon and its kind: a folder, a link, or a file whose type its name says.
public enum FileIconKind: Hashable, Sendable {
    case folder, link, file, other
}

/// The icon a file has on this platform. On a Mac the Finder's own, by the type its name says, as `NSWorkspace` gives it. On iOS a
/// symbol by the same type, coloured as the Files app colours its kinds, since iOS has no public way to the Files app's icons.
public struct FileIcon: View {
    private let name: String
    private let kind: FileIconKind

    public init(name: String, kind: FileIconKind) {
        self.name = name
        self.kind = kind
    }

    public var body: some View {
        #if os(macOS)
        Image(nsImage: NSWorkspace.shared.icon(for: FileTypes.type(of: name, kind: kind)))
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

/// A file's type by its name, and what the system calls it.
public enum FileTypes {
    public static func type(of name: String, kind: FileIconKind) -> UTType {
        switch kind {
        case .folder: return .folder
        case .link: return .symbolicLink
        case .other: return .item
        case .file:
            let suffix = (name as NSString).pathExtension
            guard !suffix.isEmpty, let type = UTType(filenameExtension: suffix) else {
                return name.hasPrefix(".") ? .plainText : .data
            }
            return type
        }
    }

    /// "Folder", "PNG image", "Swift Source": the system's words, in the system's language.
    public static func kindText(of name: String, kind: FileIconKind) -> String {
        type(of: name, kind: kind).localizedDescription ?? ""
    }

    /// A symbol and its colour, for where the system's own icons cannot be had.
    static func symbol(of name: String, kind: FileIconKind) -> (symbol: String, color: Color) {
        switch kind {
        case .folder: return ("folder.fill", Color(red: 0.35, green: 0.68, blue: 0.96))
        case .link: return ("arrowshape.turn.up.right.fill", .secondary)
        case .other: return ("questionmark.square.dashed", .secondary)
        case .file: return documentSymbol(type(of: name, kind: kind))
        }
    }

    private struct Look {
        let parent: UTType
        let symbol: String
        let color: Color
    }

    private static let looks = [
        Look(parent: .image, symbol: "photo.fill", color: .teal),
        Look(parent: .movie, symbol: "film.fill", color: .purple),
        Look(parent: .audio, symbol: "waveform", color: .pink),
        Look(parent: .pdf, symbol: "doc.richtext.fill", color: .red),
        Look(parent: .archive, symbol: "doc.zipper", color: .brown),
        Look(parent: .sourceCode, symbol: "chevron.left.forwardslash.chevron.right", color: .indigo),
        Look(parent: .script, symbol: "terminal.fill", color: .gray),
        Look(parent: .json, symbol: "curlybraces", color: .orange),
        Look(parent: .text, symbol: "doc.text.fill", color: .gray),
        Look(parent: .executable, symbol: "gearshape.fill", color: .gray)
    ]

    private static func documentSymbol(_ type: UTType) -> (symbol: String, color: Color) {
        let look = looks.first { type.conforms(to: $0.parent) }
        return (look?.symbol ?? "doc.fill", look?.color ?? .gray)
    }
}
