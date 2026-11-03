import DesignSystem
import Foundation
import Transfers
import UniformTypeIdentifiers

// A drop onto a terminal is a paste, and goes the same way: text through `TerminalPasteRouter`, so one bracketed paste after asking
// if it could run, and files or images to the machine first, then their remote paths. libghostty's own drop types the text
// unbracketed with every line run, and gives paths on this device, which mean nothing on a remote machine. Its handlers are
// overridden on a Mac and its interaction replaced on iOS, in `GhosttySurface.swift`, and `TerminalPasteFence` stands behind both.

#if canImport(UIKit)
import os
import UIKit

/// Takes libghostty's drop interaction off a view and puts this one on. The view keeps it, as an interaction's delegate is weak.
@MainActor
final class TerminalDropTarget: NSObject, UIDropInteractionDelegate {
    private let events: @MainActor () -> TerminalRendererEvents

    init(view: UIView, events: @escaping @MainActor () -> TerminalRendererEvents) {
        self.events = events
        super.init()
        for interaction in view.interactions where interaction is UIDropInteraction {
            view.removeInteraction(interaction)
        }
        view.addInteraction(UIDropInteraction(delegate: self))
    }

    func dropInteraction(_ interaction: UIDropInteraction, canHandle session: any UIDropSession) -> Bool {
        session.items.contains { Self.fileType(of: $0.itemProvider) != nil }
            || session.canLoadObjects(ofClass: NSString.self)
    }

    func dropInteraction(
        _ interaction: UIDropInteraction, sessionDidUpdate session: any UIDropSession
    ) -> UIDropProposal {
        UIDropProposal(operation: .copy)
    }

    /// The providers answer only during this call, so every load starts here.
    func dropInteraction(_ interaction: UIDropInteraction, performDrop session: any UIDropSession) {
        let events = events()
        let files = session.items.compactMap { item in
            Self.fileType(of: item.itemProvider).map { DroppedFile(provider: item.itemProvider, type: $0) }
        }
        guard files.isEmpty else {
            DroppedFile.stage(files) { urls in TerminalPasteRouter.route(.files(urls), to: events) }
            return
        }
        _ = session.loadObjects(ofClass: NSString.self) { objects in
            let text = objects.compactMap { $0 as? String }.joined()
            Task { @MainActor in if !text.isEmpty { TerminalPasteRouter.route(.text(text), to: events) } }
        }
    }

    /// An image first, then text, which drops as text, then data that is not a link. Dynamic types are the pasteboard's own.
    static func fileType(of provider: NSItemProvider) -> UTType? {
        let types = provider.registeredTypeIdentifiers.compactMap(UTType.init)
        if let image = types.first(where: { $0.conforms(to: .image) }) { return image }
        if types.contains(where: { $0.conforms(to: .text) }) { return nil }
        return types.first { !$0.isDynamic && $0.conforms(to: .data) && !$0.conforms(to: .url) }
    }
}

/// A dropped file, copied out of the drop before its provider deletes it, into a `LocalStaging.drop` directory that the paste's
/// upload removes when it is done.
private struct DroppedFile {
    let provider: NSItemProvider
    let type: UTType

    @MainActor
    static func stage(_ files: [DroppedFile], then deliver: @escaping @MainActor ([URL]) -> Void) {
        let group = DispatchGroup()
        let copied = OSAllocatedUnfairLock<[Int: URL]>(initialState: [:])
        for (index, file) in files.enumerated() {
            group.enter()
            let name = file.name
            _ = file.provider.loadFileRepresentation(forTypeIdentifier: file.type.identifier) { url, _ in
                defer { group.leave() }
                if let url, let copy = Self.copy(url, named: name) { copied.withLock { $0[index] = copy } }
            }
        }
        group.notify(queue: .main) {
            let urls = copied.withLock { $0 }.sorted { $0.key < $1.key }.map(\.value)
            MainActor.assumeIsolated { if !urls.isEmpty { deliver(urls) } }
        }
    }

    private var name: String {
        let suggested = (provider.suggestedName ?? "") as NSString
        let fallback = type.conforms(to: .image) ? "image" : "file"
        let stem = suggested.lastPathComponent.isEmpty ? fallback : suggested.lastPathComponent
        guard (stem as NSString).pathExtension.isEmpty, let ext = type.preferredFilenameExtension else { return stem }
        return "\(stem).\(ext)"
    }

    private static func copy(_ url: URL, named name: String) -> URL? {
        guard let directory = try? LocalStaging.drop.makeDirectory() else { return nil }
        let target = directory.appendingPathComponent(name)
        do {
            try FileManager.default.copyItem(at: url, to: target)
            return target
        } catch {
            try? FileManager.default.removeItem(at: directory)
            return nil
        }
    }
}
#elseif canImport(AppKit)
import AppKit

enum TerminalDrop {
    static func operation(for drag: any NSDraggingInfo) -> NSDragOperation {
        Clipboard.hasContent(drag.draggingPasteboard) ? .copy : []
    }

    @MainActor
    static func perform(_ drag: any NSDraggingInfo, _ events: TerminalRendererEvents) -> Bool {
        let content = Clipboard.content(of: drag.draggingPasteboard)
        guard content != .empty else { return false }
        TerminalPasteRouter.route(content, to: events)
        return true
    }
}
#endif
