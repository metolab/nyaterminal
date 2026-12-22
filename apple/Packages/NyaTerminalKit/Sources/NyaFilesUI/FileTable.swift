import Foundation
import NyaCore
import SwiftUI
import UniformTypeIdentifiers

#if canImport(AppKit)
import AppKit

/// High-performance macOS Finder-style file table backed by AppKit `NSTableView`.
///
/// Performance & feature highlights:
/// - **Zero Quick Look (`QLPreviewPanel`)**: completely replaced by our Unified Floating Preview (`Space` / double-click / `⌘O` / `⌘↓`).
/// - **`O(1)` updates via `rowsVersion`**: never diffs `[FileRowItem]` arrays on SwiftUI re-renders.
/// - **Zero per-cell formatting or string measurement**: all size/date/kind/permission strings are precomputed off-main-thread.
/// - **Full native AppKit responder chain**: `copy:` (`⌘C`, lazy on-demand download for system paste!), `paste:` (`⌘V`),
///   `selectAll:` (`⌘A`), `⌥⌘C` (Copy Path), `⌘F` (Filter), `⇧⌘G` (Go to Folder), `⇧⌘.` (Hidden files), `⌘↑` / `Backspace` (Up).
/// - **Full Drag-and-Drop**: drag files & folders OUT to Finder/Chrome/Slack (on-demand `NSFilePromiseProvider`) OR directly
///   into NyaTerminal's Terminal/FileTable (zero-download `NyaPasteboardType.fileRefs`); drag files, folders, or images IN
///   onto the current folder OR directly onto any highlighted subfolder row!
struct FileTable: View {
    let model: FileBrowserModel
    let onDownload: ([FileRowItem]) -> Void
    let onUpload: () -> Void
    let onGoToPath: () -> Void
    let onTogglePreviewSpace: () -> Void

    var body: some View {
        FileTableHost(
            snapshot: FileTableSnapshot(model),
            model: model,
            onDownload: onDownload,
            onUpload: onUpload,
            onGoToPath: onGoToPath,
            onTogglePreviewSpace: onTogglePreviewSpace
        )
        .onAppear {
            model.syncPreferencesIfNeeded()
        }
        .onChange(of: model.preferences.showHiddenFiles) { _, _ in
            model.syncPreferencesIfNeeded()
        }
    }
}

/// Lightweight O(1)-comparable view snapshot preventing redundant `NSTableView` updates.
private struct FileTableSnapshot: Equatable {
    let nodeId: String
    let path: String
    let rowsVersion: UInt64
    let selection: Set<String>
    let sort: FileSort
    let focusTableToken: UInt64

    @MainActor
    init(_ model: FileBrowserModel) {
        self.nodeId = model.nodeId
        self.path = model.resolvedPath
        self.rowsVersion = model.rowsVersion
        self.selection = model.selection
        self.sort = model.sort
        self.focusTableToken = model.focusTableToken
    }
}

private struct FileTableHost: NSViewRepresentable {
    let snapshot: FileTableSnapshot
    let model: FileBrowserModel
    let onDownload: ([FileRowItem]) -> Void
    let onUpload: () -> Void
    let onGoToPath: () -> Void
    let onTogglePreviewSpace: () -> Void

    func makeCoordinator() -> FileTableController {
        FileTableController(model: model)
    }

    func makeNSView(context: Context) -> NSScrollView {
        context.coordinator.scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        let controller = context.coordinator
        controller.model = model
        controller.onDownload = onDownload
        controller.onUpload = onUpload
        controller.onGoToPath = onGoToPath
        controller.onTogglePreviewSpace = onTogglePreviewSpace
        controller.apply(snapshot)
    }
}

// MARK: - NSTableView Subclass (Full Native Responder Chain: copy:, paste:, selectAll:)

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

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, window?.firstResponder === self {
            if controller?.handleKeyEquivalent(event) == true {
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    @objc func copy(_ sender: Any?) {
        controller?.copySelectedFiles()
    }

    @objc func paste(_ sender: Any?) {
        controller?.pasteFromClipboard()
    }

    @objc override func selectAll(_ sender: Any?) {
        super.selectAll(sender)
    }

    @objc func refreshFiles(_ sender: Any?) {
        controller?.model.refresh()
    }

    @objc func performFindPanelAction(_ sender: Any?) {
        controller?.model.showFilterBar = true
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)):
            return !(controller?.model.selection.isEmpty ?? true)
        case #selector(paste(_:)):
            return controller?.model.canPasteFromClipboard() ?? false
        case #selector(selectAll(_:)):
            return !(controller?.rows.isEmpty ?? true)
        case #selector(refreshFiles(_:)), #selector(performFindPanelAction(_:)):
            return true
        default:
            return super.validateUserInterfaceItem(item)
        }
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
        case .name: (96, 200)
        case .modified: (76, 114)
        case .size: (54, 66)
        case .kind: (68, 108)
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

// MARK: - Lightweight Zero-Measure Cells

final class FileNameCell: NSTableCellView {
    static let reuse = NSUserInterfaceItemIdentifier("nyaterminal.v2.files.cell.name")
    let label = NSTextField(labelWithString: "")
    private let iconView = NSImageView()
    private let symlinkBadge = NSImageView()

    init() {
        super.init(frame: .zero)
        identifier = Self.reuse
        iconView.imageScaling = .scaleProportionallyUpOrDown
        label.lineBreakMode = .byTruncatingMiddle
        label.font = .systemFont(ofSize: NSFont.systemFontSize)
        label.cell?.isScrollable = false

        symlinkBadge.image = NSImage(systemSymbolName: "arrowshape.turn.up.right.fill", accessibilityDescription: nil)
        symlinkBadge.contentTintColor = .secondaryLabelColor
        symlinkBadge.imageScaling = .scaleProportionallyDown
        symlinkBadge.isHidden = true

        for view in [iconView, label, symlinkBadge] as [NSView] {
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
            label.trailingAnchor.constraint(lessThanOrEqualTo: symlinkBadge.leadingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            symlinkBadge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            symlinkBadge.centerYAnchor.constraint(equalTo: centerYAnchor),
            symlinkBadge.widthAnchor.constraint(equalToConstant: 10),
            symlinkBadge.heightAnchor.constraint(equalToConstant: 10),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ row: FileRowItem, icon: NSImage) {
        if iconView.image !== icon {
            iconView.image = icon
        }
        if label.stringValue != row.name {
            label.stringValue = row.name
        }
        let isSymlink = row.symlinkTarget != nil
        if symlinkBadge.isHidden == isSymlink {
            symlinkBadge.isHidden = !isSymlink
        }
    }
}

final class FileTextCell: NSTableCellView {
    let label = NSTextField(labelWithString: "")

    fileprivate init(_ column: FileColumn) {
        super.init(frame: .zero)
        identifier = column.identifier
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.cell?.isScrollable = false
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

    func show(_ text: String) {
        if label.stringValue != text {
            label.stringValue = text
        }
    }
}

// MARK: - Table Controller (DataSource, Delegate, Menus, Drag-In/Out, Coalesced Auto-Fit)

@MainActor
final class FileTableController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    var model: FileBrowserModel
    var onDownload: ([FileRowItem]) -> Void = { _ in }
    var onUpload: () -> Void = {}
    var onGoToPath: () -> Void = {}
    var onTogglePreviewSpace: () -> Void = {}

    let table = FileTableView()
    let scroll = NSScrollView()

    private(set) var rows: [FileRowItem] = []
    private var rowIndex: [String: Int] = [:]
    private var appliedRowsVersion: UInt64 = .max
    private var appliedFocusToken: UInt64 = 0
    private var currentNodeId: String = ""
    private var currentPath: String = ""
    private var applying = false
    private var fitScheduled = false
    private var fitting = false

    private static let hiddenColumnsDefaultsKey = "nyaterminal.v2.files.hiddenColumns"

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
        let savedHidden = Set(UserDefaults.standard.stringArray(forKey: Self.hiddenColumnsDefaultsKey) ?? [
            FileColumn.kind.rawValue, FileColumn.permissions.rawValue,
        ])
        for colKind in FileColumn.allCases {
            let col = colKind.makeColumn()
            if colKind != .name {
                col.isHidden = savedHidden.contains(colKind.rawValue)
            }
            table.addTableColumn(col)
        }
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openClicked(_:))
        table.style = .inset
        table.rowSizeStyle = .custom
        table.rowHeight = 23
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = true
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.setDraggingSourceOperationMask(.copy, forLocal: true)
        table.registerForDraggedTypes(FileClipboardService.supportedDragTypes)

        let rowMenu = NSMenu()
        rowMenu.delegate = self
        table.menu = rowMenu

        let headerMenu = NSMenu()
        headerMenu.delegate = self
        table.headerView?.menu = headerMenu

        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsetsZero
        scroll.clipsToBounds = true

        watchWidth()
    }

    fileprivate func apply(_ snapshot: FileTableSnapshot) {
        applying = true
        defer { applying = false }

        if snapshot.focusTableToken != appliedFocusToken {
            appliedFocusToken = snapshot.focusTableToken
            DispatchQueue.main.async { [weak table] in
                guard let table else { return }
                table.window?.makeFirstResponder(table)
            }
        }

        let contextChanged = (snapshot.nodeId != currentNodeId || snapshot.path != currentPath)
        if snapshot.rowsVersion != appliedRowsVersion || contextChanged {
            appliedRowsVersion = snapshot.rowsVersion
            currentNodeId = snapshot.nodeId
            currentPath = snapshot.path
            rows = model.rows
            rowIndex = Dictionary(rows.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
            table.reloadData()
            if contextChanged && !rows.isEmpty {
                table.scrollRowToVisible(0)
            }
        }

        let sortDesc = NSSortDescriptor(key: snapshot.sort.key.rawValue, ascending: snapshot.sort.ascending)
        if table.sortDescriptors != [sortDesc] {
            table.sortDescriptors = [sortDesc]
        }

        let selectedIndexes = IndexSet(snapshot.selection.compactMap { rowIndex[$0] })
        if selectedIndexes != table.selectedRowIndexes {
            table.selectRowIndexes(selectedIndexes, byExtendingSelection: false)
        }
    }

    func movedToWindow() {
        if table.window != nil {
            scheduleFitNameColumn()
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
            cell.show(item, icon: FileTypes.nsIcon(for: item.name, kind: item.iconKind))
            return cell
        }

        let cell = (tableView.makeView(withIdentifier: column.identifier, owner: nil) as? FileTextCell)
            ?? FileTextCell(column)
        switch column {
        case .modified:
            cell.show(item.modifiedText)
        case .size:
            cell.show(item.sizeText)
        case .kind:
            cell.show(item.kindText)
        case .permissions:
            cell.show(item.permissionsText)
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
        model.notifySelectionChangedForPreview()
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard !applying,
              let first = tableView.sortDescriptors.first,
              let key = first.key.flatMap(FileSortKey.init(rawValue:))
        else { return }
        model.sort = FileSort(key: key, ascending: first.ascending)
    }

    // MARK: - Drag-Out (Files & Folders to Finder / External Apps / Terminal / Subfolders)

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard rows.indices.contains(row) else { return nil }
        let item = rows[row]
        let ref = item.transferRef(nodeId: model.nodeId)
        return model.clipboardService.makeDragOutWriter(for: ref)
    }

    // MARK: - Drag-In (Finder Files/Folders, Web Images, Internal File Refs; Supports Dropping onto Folder Rows!)

    func tableView(
        _ tableView: NSTableView,
        validateDrop info: any NSDraggingInfo,
        proposedRow row: Int,
        proposedDropOperation dropOperation: NSTableView.DropOperation
    ) -> NSDragOperation {
        let pb = info.draggingPasteboard
        guard model.clipboardService.hasPasteableFileOrImage(in: pb) else {
            return []
        }

        // If hovering directly over a folder row, highlight THAT folder as the drop target!
        if dropOperation == .on, rows.indices.contains(row), rows[row].isDirectory {
            // Prevent dropping an internal item onto itself.
            if let sourceTable = info.draggingSource as? NSTableView, sourceTable === tableView,
               tableView.selectedRowIndexes.contains(row) {
                tableView.setDropRow(-1, dropOperation: .on)
                return []
            }
            return .copy
        }

        // If dragging from this exact table onto the same folder's background, disallow redundant self-drop.
        if let sourceTable = info.draggingSource as? NSTableView, sourceTable === tableView {
            return []
        }

        tableView.setDropRow(-1, dropOperation: .on)
        return .copy
    }

    func tableView(
        _ tableView: NSTableView,
        acceptDrop info: any NSDraggingInfo,
        row: Int,
        dropOperation: NSTableView.DropOperation
    ) -> Bool {
        let targetDir: String
        if dropOperation == .on, rows.indices.contains(row), rows[row].isDirectory {
            targetDir = rows[row].path
        } else {
            targetDir = model.resolvedPath
        }

        if let payload = model.clipboardService.readPayload(
            from: info.draggingPasteboard,
            allowImageWhenPlainTextPresent: true
        ) {
            model.handleDrop(payload: payload, intoDirectory: targetDir)
            return true
        }

        let promises = model.clipboardService.readFilePromises(from: info.draggingPasteboard)
        guard !promises.isEmpty else { return false }
        model.handleFilePromisesDrop(promises, intoDirectory: targetDir)
        return true
    }

    // MARK: - Keyboard & Responder Actions

    func copySelectedFiles() {
        model.copySelectedFiles()
    }

    func pasteFromClipboard() {
        model.pasteFromClipboard()
    }

    func handleKeyEquivalent(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()

        if flags == .command {
            switch key {
            case "c":
                guard !model.selection.isEmpty else { return false }
                model.copySelectedFiles()
                return true
            case "v":
                guard model.canPasteFromClipboard() else { return false }
                model.pasteFromClipboard()
                return true
            case "f":
                model.showFilterBar = true
                return true
            case "o":
                openSelection()
                return true
            case "r":
                model.refresh()
                return true
            default:
                break
            }
        }

        if flags == [.command, .option], key == "c" {
            guard !model.selection.isEmpty else { return false }
            model.copySelectedPaths()
            return true
        }

        if flags == [.command, .shift] {
            if key == "." {
                model.showHidden.toggle()
                return true
            }
            if key == "g" {
                onGoToPath()
                return true
            }
        }

        return false
    }

    func handleKey(_ event: NSEvent) -> Bool {
        if handleKeyEquivalent(event) { return true }

        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if flags == .command {
            switch event.specialKey {
            case .downArrow?:
                openSelection()
                return true
            case .upArrow?:
                model.goUp()
                return true
            default:
                return false
            }
        }

        guard flags.isEmpty else { return false }

        // Space -> Toggle Unified Floating Preview!
        if event.charactersIgnoringModifiers == " " {
            if !event.isARepeat {
                onTogglePreviewSpace()
            }
            return true
        }

        // Return / Enter -> Open selected folder or preview selected file
        if event.keyCode == 36 || event.keyCode == 76 {
            openSelection()
            return true
        }

        // Delete / Backspace -> Go up
        if event.keyCode == 51 {
            model.goUp()
            return true
        }

        // Esc -> Clear active filter
        if event.keyCode == 53, model.showFilterBar || !model.filterQuery.isEmpty {
            model.showFilterBar = false
            model.filterQuery = ""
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

    // MARK: - NSMenuDelegate (Unified Context Menus)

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
            if row.isDirectory {
                menu.addItem(FileMenuActionItem("Open Folder") { [weak self] in self?.model.open(row) })
                if model.canPasteFromClipboard() {
                    menu.addItem(FileMenuActionItem("Paste Into Folder") { [weak self] in
                        self?.model.pasteFromClipboard(intoDirectory: row.path)
                    })
                }
            } else {
                menu.addItem(FileMenuActionItem("Preview", key: " ") { [weak self] in self?.model.preview(row) })
            }
            menu.addItem(.separator())
        }

        let copyTitle = targets.count == 1 ? "Copy \"\(targets[0].name)\"" : "Copy \(targets.count) Items"
        menu.addItem(FileMenuActionItem(copyTitle, key: "c", modifiers: .command) { [weak self] in
            self?.model.copyFiles(targets)
        })

        let copyPathTitle = targets.count == 1 ? "Copy Path" : "Copy \(targets.count) Paths"
        menu.addItem(FileMenuActionItem(copyPathTitle, key: "c", modifiers: [.command, .option]) { [weak self] in
            self?.model.copyPaths(targets)
        })

        if model.onInsertPathsInTerminal != nil {
            menu.addItem(FileMenuActionItem("Insert Path in Terminal") { [weak self] in
                self?.model.insertPathsInTerminal(targets)
            })
        }

        menu.addItem(.separator())

        menu.addItem(FileMenuActionItem("Download…") { [weak self] in self?.onDownload(targets) })

        if model.canPasteFromClipboard() {
            menu.addItem(.separator())
            menu.addItem(FileMenuActionItem("Paste Here", key: "v", modifiers: .command) { [weak self] in
                self?.model.pasteFromClipboard()
            })
        }
    }

    private func fillBackgroundMenu(_ menu: NSMenu) {
        if model.canPasteFromClipboard() {
            menu.addItem(FileMenuActionItem("Paste Here", key: "v", modifiers: .command) { [weak self] in
                self?.model.pasteFromClipboard()
            })
            menu.addItem(.separator())
        }

        menu.addItem(FileMenuActionItem("Upload Files…") { [weak self] in self?.onUpload() })
        menu.addItem(FileMenuActionItem("Go to Folder…") { [weak self] in self?.onGoToPath() })
        menu.addItem(FileMenuActionItem("Refresh", key: "r", modifiers: .command) { [weak self] in
            self?.model.refresh()
        })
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
                self?.saveHiddenColumns()
                self?.scheduleFitNameColumn()
            }
            item.state = col.isHidden ? .off : .on
            menu.addItem(item)
        }
    }

    private func saveHiddenColumns() {
        let hidden = table.tableColumns.compactMap { col -> String? in
            guard col.isHidden, let kind = FileColumn(col.identifier), kind != .name else { return nil }
            return kind.rawValue
        }
        UserDefaults.standard.set(hidden, forKey: Self.hiddenColumnsDefaultsKey)
    }

    // MARK: - Coalesced Column Auto-Fit (Never Thrashes Layout During Resize!)

    private func watchWidth() {
        scroll.contentView.postsFrameChangedNotifications = true
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(widthChanged), name: NSView.frameDidChangeNotification, object: scroll.contentView)
        nc.addObserver(self, selector: #selector(columnResized), name: NSTableView.columnDidResizeNotification, object: table)
    }

    @objc private func widthChanged(_ note: Notification) {
        scheduleFitNameColumn()
    }

    @objc private func columnResized(_ note: Notification) {
        let col = note.userInfo?["NSTableColumn"] as? NSTableColumn
        if col?.identifier != FileColumn.name.identifier {
            scheduleFitNameColumn()
        }
    }

    private func scheduleFitNameColumn() {
        guard !fitScheduled else { return }
        fitScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.fitScheduled = false
            self.fitNameColumn()
        }
    }

    private func fitNameColumn() {
        guard !fitting, let nameCol = table.tableColumn(withIdentifier: FileColumn.name.identifier) else { return }
        let room = scroll.contentView.bounds.width
        let visibleCols = table.tableColumns.filter { !$0.isHidden }
        guard room > 0, !visibleCols.isEmpty else { return }

        fitting = true
        defer { fitting = false }

        let spacing = table.intercellSpacing.width
        let insetPadding: CGFloat = 24 // `.inset` style horizontal padding
        let otherWidth = visibleCols
            .filter { $0 !== nameCol }
            .reduce(CGFloat(0)) { $0 + $1.width + spacing }

        var targetNameWidth = room - otherWidth - insetPadding

        if let dateCol = table.tableColumn(withIdentifier: FileColumn.modified.identifier), !dateCol.isHidden {
            let idealDate: CGFloat = 114
            let comfortableName: CGFloat = 148
            let delta = targetNameWidth < comfortableName
                ? -min(comfortableName - targetNameWidth, dateCol.width - dateCol.minWidth)
                : min(targetNameWidth - comfortableName, max(0, idealDate - dateCol.width))
            if abs(delta) >= 1 {
                dateCol.width += delta
                targetNameWidth -= delta
            }
        }

        let clamped = max(nameCol.minWidth, targetNameWidth.rounded(.down))
        if abs(nameCol.width - clamped) >= 1 {
            nameCol.width = clamped
        }
    }
}

@MainActor
private final class FileMenuActionItem: NSMenuItem {
    private let run: @MainActor () -> Void

    init(
        _ title: String,
        key: String = "",
        modifiers: NSEvent.ModifierFlags = [],
        run: @escaping @MainActor () -> Void
    ) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: key)
        if !key.isEmpty {
            self.keyEquivalentModifierMask = modifiers
        }
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    @objc private func fire() {
        run()
    }
}
#endif
