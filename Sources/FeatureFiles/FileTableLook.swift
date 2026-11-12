#if canImport(AppKit)
import AppKit
import DesignSystem
import Quartz
import UniformTypeIdentifiers

/// Quick Look's shared panel, as the Finder's list drives it. The table is the panel's controller, found in the main window's
/// responder chain, and this its data source and delegate: what the browser's look shows, the keys the panel does not use handed
/// back to the table, so that the arrows move through the list with the panel up, and the zoom from a row's icon and back.
@MainActor
// `@preconcurrency`: the panel asks on the main thread, which these check when asked.
final class FileTableLook: NSObject, @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    private unowned let controller: FileTableController
    private var shown: FileQuickLook.Shown?
    /// Whether the panel takes what it shows from here: as its controller's, or given directly where nothing is key to find one in.
    private var feeds = false
    private var controlling = false
    /// Set while this closes the panel, which then says it closes.
    private var closing = false
    /// Icons drawn for what shows as its icon, removed with the look.
    private var iconFolder: URL?

    init(controller: FileTableController) {
        self.controller = controller
    }

    private var table: FileTableView { controller.table }

    /// The panel brought up, brought up to date, or put away, as the browser's look has it.
    func show(_ next: FileQuickLook.Shown?) {
        guard next != shown else { return }
        guard next != nil else {
            shown = nil
            return close()
        }
        // Out of a window there is nowhere to zoom from, and no responder chain: it shows once the list is in one.
        guard let window = table.window, let panel = QLPreviewPanel.shared() else { return }
        shown = next
        if feeds, panel.isVisible {
            panel.reloadData()
            return
        }
        // The panel looks for its controller from the main window's first responder: a look begun from a menu or a sheet gives the
        // list the keyboard first, as a click on it would.
        if window.firstResponder !== table { window.makeFirstResponder(table) }
        panel.makeKeyAndOrderFront(nil)
        if !feeds { panel.updateController() }
        // With nothing key, as in a scripted run in the background, no controller is found.
        if !feeds { take(panel) }
        panel.reloadData()
    }

    private func take(_ panel: QLPreviewPanel) {
        panel.dataSource = self
        panel.delegate = self
        feeds = true
    }

    func beginControl(_ panel: QLPreviewPanel) {
        controlling = true
        take(panel)
    }

    /// The keyboard went where nothing looks, such as a terminal: the look ends. Not at once, since the list can take the panel
    /// back in the same turn, when its own window comes forward again.
    func endControl() {
        controlling = false
        Task { @MainActor [weak self] in
            guard let self, !self.controlling, self.feeds, self.shown != nil else { return }
            self.shown = nil
            self.close()
            self.controller.model.quickLook.end()
        }
    }

    private func close() {
        removeIcons()
        guard feeds else { return }
        feeds = false
        closing = true
        defer { closing = false }
        guard QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared() else { return }
        panel.orderOut(nil)
        panel.close()
    }

    // MARK: Data source

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        shown == nil ? 0 : 1
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        shown.map(lookItem)
    }

    private func lookItem(_ shown: FileQuickLook.Shown) -> LookItem {
        switch shown {
        case .file(let url, let row): LookItem(url: url, title: row.displayName)
        case .icon(let row): LookItem(url: iconFile(for: row), title: row.displayName)
        }
    }

    // MARK: Delegate

    /// The keys the panel leaves, to the list: the arrows move the selection and with it the look, Return renames, and Space, which
    /// the panel takes itself, closes it.
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard let event, event.type == .keyDown else { return false }
        table.keyDown(with: event)
        return true
    }

    func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: (any QLPreviewItem)!) -> NSRect {
        iconFrame() ?? .zero
    }

    func previewPanel(
        _ panel: QLPreviewPanel!, transitionImageFor item: (any QLPreviewItem)!,
        contentRect: UnsafeMutablePointer<NSRect>!
    ) -> Any! {
        shown.map { controller.icon(for: $0.row) }
    }

    /// Closed in the panel: by Space, Escape or its button.
    func windowWillClose(_ notification: Notification) {
        guard !closing, feeds else { return }
        feeds = false
        shown = nil
        removeIcons()
        controller.model.quickLook.end()
    }

    /// The icon of the row shown, where it is on the screen, if its row can be seen.
    private func iconFrame() -> NSRect? {
        guard let index = controller.index(of: shown?.row), let column = controller.nameColumn,
              Range(table.rows(in: table.visibleRect))?.contains(index) == true,
              let cell = table.view(atColumn: column, row: index, makeIfNecessary: false) as? FileNameCell
        else { return nil }
        return cell.iconFrameOnScreen
    }

    // MARK: Icons

    /// What has nothing to fetch, a folder or a file too big for it, shows as the Finder shows what it cannot preview: its icon,
    /// drawn large into the look's own folder in the app's cache.
    private func iconFile(for row: FileRow) -> URL? {
        let type = FileTypes.type(of: row.name, kind: row.iconKind)
        let folder = iconFolder ?? controller.model.dependencies.quickLookCache
            .appendingPathComponent("icons-\(UUID().uuidString)", isDirectory: true)
        iconFolder = folder
        let name = type.identifier.map { $0.isLetter || $0.isNumber ? $0 : "-" }
        let file = folder.appendingPathComponent(String(name)).appendingPathExtension("png")
        if FileManager.default.fileExists(atPath: file.path) { return file }
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            try Self.png(of: controller.icon(for: row), side: 512).write(to: file)
            return file
        } catch {
            return nil
        }
    }

    private static func png(of image: NSImage, side: Int) throws -> Data {
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { throw CocoaError(.fileWriteUnknown) }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return data
    }

    private func removeIcons() {
        if let iconFolder { try? FileManager.default.removeItem(at: iconFolder) }
        iconFolder = nil
    }
}

/// One thing in the panel, under its own name: a copy's file name is made safe, and an icon's is the type's.
final class LookItem: NSObject, QLPreviewItem, Sendable {
    private let url: URL?
    private let title: String

    init(url: URL?, title: String) {
        self.url = url
        self.title = title
    }

    var previewItemURL: URL! { url }
    var previewItemTitle: String! { title }
}
#endif
