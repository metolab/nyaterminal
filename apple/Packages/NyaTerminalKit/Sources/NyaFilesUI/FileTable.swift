import Foundation
import NyaCore
import os
import SwiftUI
import UniformTypeIdentifiers

#if canImport(AppKit)
import AppKit
import Quartz

/// Native macOS Finder-style list view backed by AppKit `NSTableView` + `QLPreviewPanel` Quick Look:
/// - Click selects and keeps keyboard focus
/// - `Space` toggles native Quick Look (zooming from the row's icon; arrows move Quick Look across rows!)
/// - Double-click / `⌘↓` / `⌘O` opens folder, code preview (text), or Quick Look (media/PDF/archive)
/// - `⌘↑` opens enclosing folder; `⌘R` refreshes; `⌘C` copies selected path(s); `⇧⌘.` toggles hidden files; `Esc` closes Quick Look
/// - Type-to-select jumps directly to matching filenames
/// - Right-click header toggles columns (Name / Date Modified / Size / Kind / Permissions)
/// - Drag files from Finder onto the list to upload; drag files out to Finder via `NSFilePromiseProvider`
struct FileTable: View {
    let model: FileBrowserModel
    let onDownload: ([FileRowItem]) -> Void
    let onUpload: () -> Void

    var body: some View {
        FileTableHost(
            state: FileTableState(model),
            model: model,
            onDownload: onDownload,
            onUpload: onUpload
        )
        .onChange(of: model.selection) { _, _ in
            model.quickLookFollowsSelection(foldersToo: true)
        }
        .onChange(of: model.store.preferences.showHiddenFiles) { _, _ in
            model.syncPreferencesIfNeeded()
        }
    }
}

private struct FileTableState: Equatable {
    let path: String
    let rows: [FileRowItem]
    let selection: Set<String>
    let sort: FileSort
    let shown: FileQuickLookController.Shown?

    @MainActor
    init(_ model: FileBrowserModel) {
        model.syncPreferencesIfNeeded()
        self.path = model.resolvedPath
        self.rows = model.rows
        self.selection = model.selection
        self.sort = model.sort
        self.shown = model.quickLook.shown
    }
}

private struct FileTableHost: NSViewRepresentable {
    let state: FileTableState
    let model: FileBrowserModel
    let onDownload: ([FileRowItem]) -> Void
    let onUpload: () -> Void

    func makeCoordinator() -> FileTableController {
        model.activeTables += 1
        return FileTableController(model: model)
    }

    func makeNSView(context: Context) -> NSScrollView {
        context.coordinator.scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        let controller = context.coordinator
        controller.onDownload = onDownload
        controller.onUpload = onUpload
        controller.apply(state)
    }

    static func dismantleNSView(_ view: NSScrollView, coordinator: FileTableController) {
        coordinator.look.show(nil)
        coordinator.look.detachSharedPanelIfOwned()
        let model = coordinator.model
        model.activeTables = max(0, model.activeTables - 1)
        Task { @MainActor in
            if model.activeTables == 0 {
                model.quickLook.end()
            }
        }
    }
}

// MARK: - NSTableView Subclass (Responder Chain + QLPreviewPanel Controller)

final class FileTableView: NSTableView {
    weak var controller: FileTableController?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        controller?.movedToWindow()
    }

    override func keyDown(with event: NSEvent) {
        if controller?.handleKey(event) == true { return }
        super.keyDown(with: event)
    }

    nonisolated override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        MainActor.assumeIsolated { controller != nil }
    }

    nonisolated override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { controller?.look.beginControl(panel) }
    }

    nonisolated override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { controller?.look.endControl(panel) }
    }
}

// MARK: - Finder Columns

private enum FileColumn: String, CaseIterable {
    case name
    case modified
    case size
    case kind
    case permissions

    var identifier: NSUserInterfaceItemIdentifier {
        NSUserInterfaceItemIdentifier("nyaterminal.v2.files.column.\(rawValue)")
    }

    init?(_ identifier: NSUserInterfaceItemIdentifier) {
        guard let found = Self.allCases.first(where: { $0.identifier == identifier }) else { return nil }
        self = found
    }

    var title: String {
        switch self {
        case .name: return "Name"
        case .modified: return "Date Modified"
        case .size: return "Size"
        case .kind: return "Kind"
        case .permissions: return "Permissions"
        }
    }

    var sortKey: FileSortKey? {
        switch self {
        case .name: return .name
        case .modified: return .modified
        case .size: return .size
        case .kind, .permissions: return nil
        }
    }

    @MainActor
    func makeColumn() -> NSTableColumn {
        let col = NSTableColumn(identifier: identifier)
        col.title = title
        let (minW, idealW): (CGFloat, CGFloat) = switch self {
        case .name: (90, 200)
        case .modified: (70, 126)
        case .size: (52, 64)
        case .kind: (64, 110)
        case .permissions: (80, 92)
        }
        col.minWidth = minW
        col.width = idealW
        col.isHidden = (self == .kind || self == .permissions)
        if let sortKey {
            col.sortDescriptorPrototype = NSSortDescriptor(key: sortKey.rawValue, ascending: true)
        }
        if self == .size {
            col.headerCell.alignment = .right
        }
        return col
    }
}

// MARK: - Cells

final class FileNameCell: NSTableCellView {
    static let reuse = NSUserInterfaceItemIdentifier("nyaterminal.v2.files.cell.name")
    let label = NSTextField(labelWithString: "")
    private let iconView = NSImageView()

    init() {
        super.init(frame: .zero)
        identifier = Self.reuse
        iconView.imageScaling = .scaleProportionallyUpOrDown
        label.lineBreakMode = .byTruncatingMiddle
        label.font = .systemFont(ofSize: NSFont.systemFontSize)
        label.cell?.isScrollable = false

        for view in [iconView, label] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        imageView = iconView
        textField = label

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),
            label.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ row: FileRowItem, icon: NSImage) {
        iconView.image = icon
        if label.stringValue != row.name {
            label.stringValue = row.name
        }
    }

    /// Screen-space frame of the icon for macOS Quick Look zoom animation.
    var iconFrameOnScreen: NSRect? {
        guard let window else { return nil }
        return window.convertToScreen(iconView.convert(iconView.bounds, to: nil))
    }
}

final class FileTextCell: NSTableCellView {
    let label = NSTextField(labelWithString: "")
    private var choices: [String] = []
    private var lastWidth: CGFloat = -1

    fileprivate init(_ column: FileColumn) {
        super.init(frame: .zero)
        identifier = column.identifier
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        switch column {
        case .size:
            label.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            label.alignment = .right
        case .permissions:
            label.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        default:
            label.font = .systemFont(ofSize: NSFont.systemFontSize)
        }
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ texts: [String]) {
        if choices == texts && abs(bounds.width - lastWidth) < 0.5 {
            return
        }
        choices = texts
        lastWidth = -1
        pickText()
    }

    override func layout() {
        super.layout()
        if choices.count > 1 && abs(bounds.width - lastWidth) >= 0.5 {
            pickText()
        }
    }

    private func pickText() {
        lastWidth = bounds.width
        if choices.count <= 1 {
            let text = choices.first ?? ""
            if label.stringValue != text {
                label.stringValue = text
            }
            return
        }
        let room = bounds.width - 4
        let attrs: [NSAttributedString.Key: Any] = [.font: label.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)]
        let fits = choices.first { ($0 as NSString).size(withAttributes: attrs).width <= room }
        let text = fits ?? choices.last ?? ""
        if label.stringValue != text {
            label.stringValue = text
        }
    }
}

@MainActor
final class FileDates {
    private let formatters: [DateFormatter] = [
        (.long, .short), (.medium, .short), (.short, .short), (.short, .none),
    ].map { d, t in
        let f = DateFormatter()
        f.dateStyle = d
        f.timeStyle = t
        f.doesRelativeDateFormatting = true
        return f
    }

    func texts(for date: Date?) -> [String] {
        guard let date else { return ["--"] }
        return formatters.map { $0.string(from: date) }
    }
}

// MARK: - Table Controller (DataSource, Delegate, Menus, Drag-In Upload, Column Fit)

@MainActor
final class FileTableController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    let model: FileBrowserModel
    var onDownload: ([FileRowItem]) -> Void = { _ in }
    var onUpload: () -> Void = {}

    let table = FileTableView()
    let scroll = NSScrollView()
    private(set) lazy var look = FileTableLook(controller: self)

    private(set) var rows: [FileRowItem] = []
    private var rowIndex: [String: Int] = [:]
    private var currentPath: String = ""
    private var applying = false
    private var fitting = false
    private let dates = FileDates()
    private var latestState: FileTableState?

    init(model: FileBrowserModel) {
        self.model = model
        super.init()
        configure()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    private func configure() {
        table.controller = self
        for col in FileColumn.allCases {
            table.addTableColumn(col.makeColumn())
        }
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openClicked(_:))
        table.style = .inset
        table.rowSizeStyle = .custom
        table.rowHeight = 22
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = true
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.registerForDraggedTypes([.fileURL])

        let rowMenu = NSMenu()
        rowMenu.delegate = self
        table.menu = rowMenu

        let headerMenu = NSMenu()
        headerMenu.delegate = self
        table.headerView?.menu = headerMenu

        table.autosaveName = "nyaterminal.v2.files.table"
        table.autosaveTableColumns = true

        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder

        watchWidth()
    }

    var nameColumnIndex: Int? {
        let idx = table.column(withIdentifier: FileColumn.name.identifier)
        return idx >= 0 ? idx : nil
    }

    func index(of row: FileRowItem?) -> Int? {
        row.flatMap { rowIndex[$0.id] }
    }

    func icon(for row: FileRowItem) -> NSImage {
        FileTypes.nsIcon(for: row.name, kind: row.iconKind)
    }

    fileprivate func apply(_ state: FileTableState) {
        latestState = state
        applying = true
        defer { applying = false }

        if state.rows != rows {
            rows = state.rows
            rowIndex = Dictionary(rows.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
            table.reloadData()
        }
        if state.path != currentPath {
            currentPath = state.path
            if !rows.isEmpty {
                table.scrollRowToVisible(0)
            }
        }
        let sortDesc = NSSortDescriptor(key: state.sort.key.rawValue, ascending: state.sort.ascending)
        if table.sortDescriptors != [sortDesc] {
            table.sortDescriptors = [sortDesc]
        }
        let selectedIndexes = IndexSet(state.selection.compactMap { rowIndex[$0] })
        if selectedIndexes != table.selectedRowIndexes {
            table.selectRowIndexes(selectedIndexes, byExtendingSelection: false)
        }
        look.show(state.shown)
    }

    func movedToWindow() {
        if table.window == nil {
            look.show(nil)
            look.detachSharedPanelIfOwned()
        } else {
            look.show(latestState?.shown)
            fitNameColumn()
        }
    }

    // MARK: - NSTableViewDataSource & Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        rows.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row),
              let colId = tableColumn?.identifier,
              let column = FileColumn(colId)
        else { return nil }

        let item = rows[row]
        if column == .name {
            let cell = (tableView.makeView(withIdentifier: FileNameCell.reuse, owner: nil) as? FileNameCell)
                ?? FileNameCell()
            cell.show(item, icon: icon(for: item))
            return cell
        }

        let cell = (tableView.makeView(withIdentifier: column.identifier, owner: nil) as? FileTextCell)
            ?? FileTextCell(column)
        switch column {
        case .modified:
            cell.show(dates.texts(for: item.modified))
        case .size:
            cell.show([item.sizeText])
        case .kind:
            cell.show([item.kindText])
        case .permissions:
            cell.show([item.permissionsText])
        case .name:
            break
        }
        return cell
    }

    func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
        guard tableColumn?.identifier == FileColumn.name.identifier, rows.indices.contains(row) else { return nil }
        return rows[row].name
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !applying else { return }
        model.selection = Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].id : nil })
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard !applying,
              let first = tableView.sortDescriptors.first,
              let key = first.key.flatMap(FileSortKey.init(rawValue:))
        else { return }
        model.sort = FileSort(key: key, ascending: first.ascending)
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard rows.indices.contains(row), !rows[row].isDirectory else { return nil }
        return FileDragOutPromise(row: rows[row], store: model.store, nodeId: model.nodeId)
    }

    // Drag files from Finder onto table to upload
    func tableView(
        _ tableView: NSTableView,
        validateDrop info: any NSDraggingInfo,
        proposedRow row: Int,
        proposedDropOperation dropOperation: NSTableView.DropOperation
    ) -> NSDragOperation {
        let pb = info.draggingPasteboard
        if pb.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) {
            tableView.setDropRow(-1, dropOperation: .on)
            return .copy
        }
        return []
    }

    func tableView(
        _ tableView: NSTableView,
        acceptDrop info: any NSDraggingInfo,
        row: Int,
        dropOperation: NSTableView.DropOperation
    ) -> Bool {
        let pb = info.draggingPasteboard
        guard let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty
        else { return false }
        model.upload(localURLs: urls)
        return true
    }

    // MARK: - Finder Keyboard Navigation

    func handleKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()

        if flags == .command {
            switch event.specialKey {
            case .downArrow?:
                openSelection()
                return true
            case .upArrow?:
                model.goUp()
                return true
            default:
                switch key {
                case "o":
                    openSelection()
                    return true
                case "r":
                    model.refresh()
                    return true
                case "c":
                    let sel = model.selectedRows
                    guard !sel.isEmpty else { return false }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(sel.map(\.path).joined(separator: "\n"), forType: .string)
                    return true
                default:
                    return false
                }
            }
        }

        if flags == [.command, .shift], key == "." {
            model.showHidden.toggle()
            return true
        }

        guard flags.isEmpty else { return false }

        if event.charactersIgnoringModifiers == " " {
            if !event.isARepeat {
                model.toggleQuickLook(foldersToo: true)
            }
            return true
        }
        if event.keyCode == 53, model.quickLook.state != nil {
            model.quickLook.end()
            return true
        }
        return false
    }

    private func openSelection() {
        guard let row = model.singleSelection else {
            NSSound.beep()
            return
        }
        model.open(row)
    }

    @objc private func openClicked(_ sender: Any?) {
        let clicked = table.clickedRow
        guard rows.indices.contains(clicked) else { return }
        model.open(rows[clicked])
    }

    func lookAt(_ row: FileRowItem) {
        if let idx = rowIndex[row.id] {
            table.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
        }
        model.beginQuickLook(row, foldersToo: true)
    }

    // MARK: - NSMenuDelegate (Row, Empty Background, Table Header)

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if menu === table.headerView?.menu {
            fillColumnsMenu(menu)
        } else {
            fillRowOrBackgroundMenu(menu)
        }
    }

    private var clickedRows: [FileRowItem] {
        let clicked = table.clickedRow
        guard rows.indices.contains(clicked) else { return [] }
        if table.selectedRowIndexes.contains(clicked) {
            return table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0] : nil }
        }
        return [rows[clicked]]
    }

    private func fillRowOrBackgroundMenu(_ menu: NSMenu) {
        let targets = clickedRows
        guard !targets.isEmpty else {
            fillBackgroundMenu(menu)
            return
        }
        let single = targets.count == 1 ? targets.first : nil

        if let row = single {
            menu.addItem(FileMenuActionItem("Open") { [weak self] in self?.model.open(row) })
            menu.addItem(FileMenuActionItem("Quick Look") { [weak self] in self?.lookAt(row) })
            if !row.isDirectory {
                menu.addItem(FileMenuActionItem("Code Preview") { [weak self] in
                    self?.model.openCodePreview(path: row.path, line: nil)
                })
            }
            menu.addItem(.separator())
        }

        if targets.contains(where: { !$0.isDirectory }) {
            menu.addItem(FileMenuActionItem("Download…") { [weak self] in self?.onDownload(targets) })
        }

        if let row = single {
            menu.addItem(FileMenuActionItem("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(row.path, forType: .string)
            })
        } else if targets.count > 1 {
            menu.addItem(FileMenuActionItem("Copy Paths") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(targets.map(\.path).joined(separator: "\n"), forType: .string)
            })
        }
    }

    private func fillBackgroundMenu(_ menu: NSMenu) {
        menu.addItem(FileMenuActionItem("Upload File…") { [weak self] in self?.onUpload() })
        menu.addItem(FileMenuActionItem("Refresh") { [weak self] in self?.model.refresh() })
        menu.addItem(.separator())

        let sortMenu = NSMenu(title: "Sort By")
        for (key, title) in [(FileSortKey.name, "Name"), (.modified, "Date Modified"), (.size, "Size")] {
            let item = FileMenuActionItem(title) { [weak self] in self?.model.sort.key = key }
            item.state = model.sort.key == key ? .on : .off
            sortMenu.addItem(item)
        }
        sortMenu.addItem(.separator())
        let asc = FileMenuActionItem("Ascending") { [weak self] in self?.model.sort.ascending.toggle() }
        asc.state = model.sort.ascending ? .on : .off
        sortMenu.addItem(asc)

        let sortItem = NSMenuItem(title: "Sort By", action: nil, keyEquivalent: "")
        sortItem.submenu = sortMenu
        menu.addItem(sortItem)

        let hidden = FileMenuActionItem("Show Hidden Files") { [weak self] in self?.model.showHidden.toggle() }
        hidden.state = model.showHidden ? .on : .off
        menu.addItem(hidden)
    }

    private func fillColumnsMenu(_ menu: NSMenu) {
        for col in table.tableColumns {
            guard let kind = FileColumn(col.identifier), kind != .name else { continue }
            let item = FileMenuActionItem(kind.title) { [weak self] in
                col.isHidden.toggle()
                self?.fitNameColumn()
            }
            item.state = col.isHidden ? .off : .on
            menu.addItem(item)
        }
    }

    // MARK: - Finder Column Auto-Fit

    private func watchWidth() {
        scroll.contentView.postsFrameChangedNotifications = true
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(widthChanged), name: NSView.frameDidChangeNotification, object: scroll.contentView)
        nc.addObserver(self, selector: #selector(columnResized), name: NSTableView.columnDidResizeNotification, object: table)
    }

    @objc private func widthChanged(_ note: Notification) {
        fitNameColumn()
    }

    @objc private func columnResized(_ note: Notification) {
        let col = note.userInfo?["NSTableColumn"] as? NSTableColumn
        if col?.identifier != FileColumn.name.identifier {
            fitNameColumn()
        }
    }

    private func fitNameColumn() {
        guard !fitting, let nameCol = table.tableColumn(withIdentifier: FileColumn.name.identifier) else { return }
        let room = scroll.contentView.bounds.width
        let shown = table.tableColumns.indices.filter { !table.tableColumns[$0].isHidden }
        guard room > 0, let first = shown.first, let last = shown.last else { return }

        fitting = true
        defer { fitting = false }
        table.tile()
        let needed = table.rect(ofColumn: last).maxX + table.rect(ofColumn: first).minX
        var width = nameCol.width + room - needed

        if let dateCol = table.tableColumn(withIdentifier: FileColumn.modified.identifier), !dateCol.isHidden {
            let ideal: CGFloat = 126
            let comfortableName: CGFloat = 140
            let change = width < comfortableName
                ? -min(comfortableName - width, dateCol.width - dateCol.minWidth)
                : min(width - comfortableName, max(0, ideal - dateCol.width))
            dateCol.width += change
            width -= change
        }

        width = max(nameCol.minWidth, width.rounded(.down))
        if abs(nameCol.width - width) >= 1 {
            nameCol.width = width
        }
    }
}

// MARK: - Native macOS QLPreviewPanel DataSource & Delegate (Safe Unretained-Pointer Cleanup)

@MainActor
final class FileTableLook: NSObject, @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    private unowned let controller: FileTableController
    private var shown: FileQuickLookController.Shown?
    private var feeds = false
    private var controlling = false
    private var closing = false
    private let iconFolderLock = OSAllocatedUnfairLock<URL?>(initialState: nil)

    init(controller: FileTableController) {
        self.controller = controller
    }

    deinit {
        let folder = iconFolderLock.withLock { f -> URL? in
            let prev = f
            f = nil
            return prev
        }
        if let folder {
            try? FileManager.default.removeItem(at: folder)
        }
        // `QLPreviewPanel.dataSource` and `delegate` are Obj-C `assign` (unsafe_unretained) pointers!
        // Always nil them out if this instance is still attached when deallocated.
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared() {
                    if panel.dataSource === self { panel.dataSource = nil }
                    if panel.delegate === self { panel.delegate = nil }
                }
            }
        }
    }

    private var table: FileTableView { controller.table }

    func show(_ next: FileQuickLookController.Shown?) {
        guard next != shown else { return }
        guard next != nil else {
            shown = nil
            close()
            return
        }
        guard let window = table.window, let panel = QLPreviewPanel.shared() else { return }
        shown = next

        if feeds, panel.isVisible {
            panel.reloadData()
            return
        }
        if window.firstResponder !== table {
            window.makeFirstResponder(table)
        }
        panel.makeKeyAndOrderFront(nil)
        if !feeds { panel.updateController() }
        if !feeds { take(panel) }
        panel.reloadData()
    }

    private func take(_ panel: QLPreviewPanel) {
        panel.dataSource = self
        panel.delegate = self
        feeds = true
    }

    func detachSharedPanelIfOwned(_ panel: QLPreviewPanel? = nil) {
        let target: QLPreviewPanel?
        if let panel {
            target = panel
        } else if QLPreviewPanel.sharedPreviewPanelExists() {
            target = QLPreviewPanel.shared()
        } else {
            target = nil
        }
        guard let p = target else { return }
        if p.dataSource === self { p.dataSource = nil }
        if p.delegate === self { p.delegate = nil }
    }

    func beginControl(_ panel: QLPreviewPanel) {
        controlling = true
        take(panel)
    }

    func endControl(_ panel: QLPreviewPanel? = nil) {
        controlling = false
        detachSharedPanelIfOwned(panel)
        Task { @MainActor [weak self] in
            guard let self, !self.controlling, self.feeds, self.shown != nil else { return }
            self.shown = nil
            self.close()
            self.controller.model.quickLook.end()
        }
    }

    private func close() {
        removeIcons()
        guard feeds else {
            detachSharedPanelIfOwned()
            return
        }
        feeds = false
        closing = true
        defer { closing = false }
        guard QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared() else { return }
        detachSharedPanelIfOwned(panel)
        panel.orderOut(nil)
        panel.close()
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        shown == nil ? 0 : 1
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        guard let shown else { return nil }
        switch shown {
        case .file(let url, let row):
            return QuickLookPreviewItem(url: url, title: row.name)
        case .icon(let row):
            return QuickLookPreviewItem(url: iconFile(for: row), title: row.name)
        }
    }

    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard let event, event.type == .keyDown else { return false }
        table.keyDown(with: event)
        return true
    }

    func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: (any QLPreviewItem)!) -> NSRect {
        iconFrameOnScreen() ?? .zero
    }

    func previewPanel(
        _ panel: QLPreviewPanel!,
        transitionImageFor item: (any QLPreviewItem)!,
        contentRect: UnsafeMutablePointer<NSRect>!
    ) -> Any! {
        shown.map { controller.icon(for: $0.row) }
    }

    func windowWillClose(_ notification: Notification) {
        guard !closing, feeds else { return }
        feeds = false
        shown = nil
        detachSharedPanelIfOwned(notification.object as? QLPreviewPanel)
        removeIcons()
        controller.model.quickLook.end()
    }

    private func iconFrameOnScreen() -> NSRect? {
        guard let idx = controller.index(of: shown?.row),
              let col = controller.nameColumnIndex,
              Range(table.rows(in: table.visibleRect))?.contains(idx) == true,
              let cell = table.view(atColumn: col, row: idx, makeIfNecessary: false) as? FileNameCell
        else { return nil }
        return cell.iconFrameOnScreen
    }

    private func iconFile(for row: FileRowItem) -> URL? {
        let ut = FileTypes.type(of: row.name, kind: row.iconKind)
        let folder = iconFolderLock.withLock { existing -> URL in
            if let existing { return existing }
            let created = FileManager.default.temporaryDirectory
                .appendingPathComponent("nyaterminal-ql-icons-\(UUID().uuidString)", isDirectory: true)
            existing = created
            return created
        }
        let safe = ut.identifier.map { $0.isLetter || $0.isNumber ? $0 : "-" }
        let file = folder.appendingPathComponent(String(safe)).appendingPathExtension("png")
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
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { throw CocoaError(.fileWriteUnknown) }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        guard let data = rep.representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return data
    }

    private func removeIcons() {
        let folder = iconFolderLock.withLock { f -> URL? in
            let prev = f
            f = nil
            return prev
        }
        if let folder {
            try? FileManager.default.removeItem(at: folder)
        }
    }
}

private final class QuickLookPreviewItem: NSObject, QLPreviewItem, Sendable {
    private let url: URL?
    private let title: String

    init(url: URL?, title: String) {
        self.url = url
        self.title = title
    }

    var previewItemURL: URL! { url }
    var previewItemTitle: String! { title }
}

@MainActor
private final class FileMenuActionItem: NSMenuItem {
    private let run: @MainActor () -> Void

    init(_ title: String, run: @escaping @MainActor () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    @objc private func fire() {
        run()
    }
}

/// Native macOS `NSFilePromiseProvider` enabling drag-out from the remote/local Files table directly into Finder.
private final class FileDragOutPromise: NSFilePromiseProvider, NSFilePromiseProviderDelegate {
    private static let sharedWorkQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "moe.lyn.nyaterminal.v2.dragout"
        q.maxConcurrentOperationCount = 4
        q.qualityOfService = .userInitiated
        return q
    }()

    private let row: FileRowItem
    private let store: FleetStore
    private let nodeId: String

    @MainActor
    init(row: FileRowItem, store: FleetStore, nodeId: String) {
        self.row = row
        self.store = store
        self.nodeId = nodeId
        super.init()
        self.fileType = FileTypes.type(of: row.name, kind: row.iconKind).identifier
        self.delegate = self
    }

    @MainActor
    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        row.name.replacingOccurrences(of: "/", with: "_")
    }

    @MainActor
    func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue {
        Self.sharedWorkQueue
    }

    func filePromiseProvider(
        _ provider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        let storeRef = store
        let nid = nodeId
        let remotePath = row.path
        Task {
            do {
                if nid == "local", FileManager.default.fileExists(atPath: remotePath) {
                    try FileManager.default.copyItem(at: URL(fileURLWithPath: remotePath), to: url)
                } else {
                    _ = try await storeRef.downloadFile(nodeId: nid, remotePath: remotePath, localPath: url.path)
                }
                completionHandler(nil)
            } catch {
                completionHandler(error)
            }
        }
    }
}
#endif
