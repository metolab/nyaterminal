import Foundation
import NyaCore
import os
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

/// Thread-safe, extension-keyed cache for `UTType`, kind labels, and `NSImage` Finder icons.
/// Eliminates repeated LaunchServices (`UTType(filenameExtension:)`) and `NSWorkspace.shared.icon(for:)`
/// lookups when listing or scrolling thousands of rows.
public enum FileTypes {
    private struct MetadataEntry: Sendable {
        let utType: UTType
        let kindText: String
    }

    private static let maxCacheEntries = 512
    private static let metadataCache = OSAllocatedUnfairLock<[String: MetadataEntry]>(initialState: [:])

    #if canImport(AppKit)
    @MainActor private static var iconCache: [String: NSImage] = [:]

    @MainActor
    public static func nsIcon(for name: String, kind: FileIconKind) -> NSImage {
        let cacheKey = iconCacheKey(for: name, kind: kind)
        if let cached = iconCache[cacheKey] {
            return cached
        }
        let ut = type(of: name, kind: kind)
        let img = NSWorkspace.shared.icon(for: ut)
        img.size = NSSize(width: 16, height: 16)
        if iconCache.count >= maxCacheEntries {
            iconCache.removeAll(keepingCapacity: true)
        }
        iconCache[cacheKey] = img
        return img
    }

    @MainActor
    public static func largeNSIcon(for name: String, kind: FileIconKind, size: CGFloat = 64) -> NSImage {
        let ut = type(of: name, kind: kind)
        let img = NSWorkspace.shared.icon(for: ut)
        let copy = (img.copy() as? NSImage) ?? img
        copy.size = NSSize(width: size, height: size)
        return copy
    }

    /// Pre-warms the most frequent icons once so the very first File Manager open never stalls.
    @MainActor
    public static func prewarmCommonIcons() {
        _ = nsIcon(for: "folder", kind: .folder)
        _ = nsIcon(for: "file.txt", kind: .file)
        _ = nsIcon(for: "file.bin", kind: .file)
        _ = nsIcon(for: "link", kind: .link)
    }
    #endif

    private static func iconCacheKey(for name: String, kind: FileIconKind) -> String {
        switch kind {
        case .folder: return "__folder__"
        case .link: return "__link__"
        case .other: return "__other__"
        case .file:
            let ext = (name as NSString).pathExtension.lowercased()
            if !ext.isEmpty { return "ext:\(ext)" }
            return name.hasPrefix(".") ? "__dotfile__" : "__noext__"
        }
    }

    private static func metadata(for name: String, kind: FileIconKind) -> MetadataEntry {
        let key = iconCacheKey(for: name, kind: kind)
        if let hit = metadataCache.withLock({ $0[key] }) {
            return hit
        }
        let ut: UTType
        switch kind {
        case .folder: ut = .folder
        case .link: ut = .symbolicLink
        case .other: ut = .item
        case .file:
            let ext = (name as NSString).pathExtension.lowercased()
            if !ext.isEmpty, let resolved = UTType(filenameExtension: ext) {
                ut = resolved
            } else {
                ut = name.hasPrefix(".") ? .plainText : .data
            }
        }
        let entry = MetadataEntry(
            utType: ut,
            kindText: ut.localizedDescription ?? (kind == .folder ? "Folder" : "Document")
        )
        metadataCache.withLock { cache in
            if cache.count >= maxCacheEntries {
                cache.removeAll(keepingCapacity: true)
            }
            cache[key] = entry
        }
        return entry
    }

    public static func type(of name: String, kind: FileIconKind) -> UTType {
        metadata(for: name, kind: kind).utType
    }

    public static func kindText(of name: String, kind: FileIconKind) -> String {
        metadata(for: name, kind: kind).kindText
    }

    public static func isLikelyTextFile(name: String, kind: FileIconKind) -> Bool {
        guard kind == .file || kind == .link else { return false }
        let cat = FileClassification.classify(name: name, isDirectory: false)
        if cat.isTextLike { return true }
        if cat == .image || cat == .video || cat == .audio || cat == .pdf || cat == .archive {
            return false
        }
        let ut = type(of: name, kind: kind)
        if ut.conforms(to: .image) || ut.conforms(to: .movie) || ut.conforms(to: .audio)
            || ut.conforms(to: .pdf) || ut.conforms(to: .archive) || ut.conforms(to: .executable) {
            return false
        }
        return ut.conforms(to: .text) || ut.conforms(to: .sourceCode) || ut.conforms(to: .json) || ut.conforms(to: .xml)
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
        s.reserveCapacity(10)
        for (mask, ch) in bits {
            s.append((mode & mask) != 0 ? ch : "-")
        }
        return s
    }

    public static func symbol(of name: String, kind: FileIconKind) -> (symbol: String, color: Color) {
        switch kind {
        case .folder: return ("folder.fill", Color(red: 0.35, green: 0.68, blue: 0.96))
        case .link: return ("arrowshape.turn.up.right.fill", .secondary)
        case .other: return ("questionmark.square.dashed", .secondary)
        case .file:
            switch FileClassification.classify(name: name, isDirectory: false) {
            case .image: return ("photo.fill", .teal)
            case .video: return ("film.fill", .purple)
            case .audio: return ("waveform", .pink)
            case .pdf: return ("doc.richtext.fill", .red)
            case .archive: return ("doc.zipper", .brown)
            case .markdown: return ("doc.text.magnifyingglass", .blue)
            case .html: return ("globe", .orange)
            case .code: return ("chevron.left.forwardslash.chevron.right", .indigo)
            case .plainText: return ("doc.text.fill", .gray)
            case .directory: return ("folder.fill", Color(red: 0.35, green: 0.68, blue: 0.96))
            case .binary: return ("doc.fill", .gray)
            }
        }
    }
}

/// Shared, thread-safe metadata formatter avoiding per-cell / per-table `DateFormatter` and `ByteCountFormatter` allocations.
public enum FileMetadataFormatter {
    private struct Formatters: @unchecked Sendable {
        let byteFormatter: ByteCountFormatter
        let todayFormatter: DateFormatter
        let thisYearFormatter: DateFormatter
        let olderFormatter: DateFormatter
        let fullDateFormatter: DateFormatter
        let calendar: Calendar

        init() {
            let bf = ByteCountFormatter()
            bf.countStyle = .file
            self.byteFormatter = bf

            let today = DateFormatter()
            today.dateFormat = "'Today' HH:mm"
            self.todayFormatter = today

            let year = DateFormatter()
            year.setLocalizedDateFormatFromTemplate("MMMdHHmm")
            self.thisYearFormatter = year

            let older = DateFormatter()
            older.dateFormat = "yyyy-MM-dd"
            self.olderFormatter = older

            let full = DateFormatter()
            full.dateStyle = .medium
            full.timeStyle = .medium
            self.fullDateFormatter = full

            self.calendar = Calendar.current
        }
    }

    private static let shared = OSAllocatedUnfairLock<Formatters>(initialState: Formatters())

    public static func formatSize(_ bytes: UInt64, isDirectory: Bool) -> String {
        guard !isDirectory else { return "--" }
        return shared.withLock { $0.byteFormatter.string(fromByteCount: Int64(clamping: bytes)) }
    }

    public static func formatCompactDate(_ date: Date?, referenceNow: Date = Date()) -> String {
        guard let date else { return "--" }
        return shared.withLock { f in
            if f.calendar.isDate(date, inSameDayAs: referenceNow) {
                return f.todayFormatter.string(from: date)
            }
            if f.calendar.component(.year, from: date) == f.calendar.component(.year, from: referenceNow) {
                return f.thisYearFormatter.string(from: date)
            }
            return f.olderFormatter.string(from: date)
        }
    }

    public static func formatFullDate(_ date: Date?) -> String {
        guard let date else { return "Unknown" }
        return shared.withLock { $0.fullDateFormatter.string(from: date) }
    }
}

/// Native file icon view backed by `FileTypes`'s process-wide icon cache.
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
