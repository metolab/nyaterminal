import Foundation

#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// What a paste holds, in the order it is looked for: files, then text, then an image. Copying a file also leaves its name as text, so
/// files come first. A table or a page leaves text and a picture of it, and the text is what was meant.
public enum ClipboardContent: Hashable, Sendable {
    case empty
    case text(String)
    case files([URL])
    case image(Data, name: String)
}

public extension Clipboard {
    #if DEBUG
    /// Puts a file or text on a private, named pasteboard, for automation. Never the system's.
    @MainActor
    static func placeOnPrivatePasteboard(named name: String, file: URL?, text: String?) {
        #if os(macOS)
        let board = NSPasteboard(name: NSPasteboard.Name(name))
        board.clearContents()
        if let file { board.writeObjects([file as NSURL]) }
        if let text { board.setString(text, forType: .string) }
        #else
        let board = UIPasteboard(name: UIPasteboard.Name(name), create: true)
        board?.items = []
        if let file { board?.urls = [file] }
        if let text { board?.string = text }
        #endif
    }
    #endif

    /// The system's pasteboard, or a named one, which is how tests keep away from what a person has copied.
    @MainActor
    static func content(named name: String? = nil) -> ClipboardContent {
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["NYA_TEST_PASTE_FILE"] {
            return .files([URL(fileURLWithPath: path)])
        }
        #endif
        #if os(macOS)
        return content(of: name.map { NSPasteboard(name: NSPasteboard.Name($0)) } ?? NSPasteboard.general)
        #else
        let board = name.flatMap { UIPasteboard(name: UIPasteboard.Name($0), create: true) } ?? UIPasteboard.general
        // `has...` asks nothing of the system. Only reading a value can raise iOS's own notice about pasting.
        if board.hasURLs, let urls = board.urls?.filter(\.isFileURL), !urls.isEmpty { return .files(urls) }
        if board.hasStrings, let text = board.string, !text.isEmpty { return .text(text) }
        if board.hasImages, let png = board.image?.pngData() { return .image(png, name: "pasted-image.png") }
        return .empty
        #endif
    }

    #if os(macOS)
    /// What a pasteboard holds, as a paste reads it. A drag's own pasteboard goes through here as well, so a drop is a paste.
    @MainActor
    static func content(of board: NSPasteboard) -> ClipboardContent {
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !urls.isEmpty { return .files(urls) }
        if let text = board.string(forType: .string), !text.isEmpty { return .text(text) }
        if let png = board.data(forType: .png) { return .image(png, name: "pasted-image.png") }
        if let tiff = board.data(forType: .tiff), let png = NSBitmapImageRep(data: tiff)?.representation(using: .png,
            properties: [:]) {
            return .image(png, name: "pasted-image.png")
        }
        return .empty
    }

    /// Whether a drag holds anything `content(of:)` reads, without reading it.
    static func hasContent(_ board: NSPasteboard) -> Bool {
        board.availableType(from: [.fileURL, .string, .png, .tiff]) != nil
    }
    #endif
}
