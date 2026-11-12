#if canImport(AppKit)
import AppKit
import DesignSystem
import HostLink

/// What the table shows, read from the browser in a view's body, so that SwiftUI brings the table up to date when any of it changes.
struct FileTableState: Equatable {
    let path: RemotePath?
    let rows: [FileRow]
    let selection: Set<String>
    let sort: FileSort
    let shown: FileQuickLook.Shown?
    let scrollTarget: FileScrollTarget?

    @MainActor init(_ model: FileBrowserModel) {
        path = model.path
        rows = model.rows
        selection = model.selection
        sort = model.sort
        shown = model.quickLook.shown
        scrollTarget = model.scrollTarget
    }
}

/// The table's data, its delegate and its keys: the browser's rows shown, and what is done to them told back to the browser.
@MainActor
final class FileTableController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    var model: FileBrowserModel
    var download: ([FileRow]) -> Void = { _ in }
    var upload: () -> Void = {}
    var recorder: FrameRecorder?
    let table = FileTableView()
    let scroll = NSScrollView()
    private(set) lazy var look = FileTableLook(controller: self)
    private(set) var rows: [FileRow] = []
    private var rowIndex: [String: Int] = [:]
    private var path: RemotePath?
    /// Set while the browser's state is put into the table: what the table then says back is the browser's own.
    private var applying = false
    private var icons: [String: NSImage] = [:]
    /// The row being renamed in place, and whether Escape took it back. What the browser says meanwhile waits (`pending`).
    var renaming: FileRow?
    var renameCancelled = false
    var pending: FileTableState?
    private var latest: FileTableState?
    /// Set while the columns are fitted to the panel, which resizes them.
    var fitting = false
    private let dates = FileDates()

    init(model: FileBrowserModel) {
        self.model = model
        super.init()
        configure()
    }

    private func configure() {
        table.controller = self
        for column in FileColumn.allCases { table.addTableColumn(column.makeColumn()) }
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
        table.setAccessibilityIdentifier("files.list")
        table.menu = menu()
        table.headerView?.menu = menu()
        // Widths, order and what is hidden, kept as the Finder keeps them.
        table.autosaveName = "files.table"
        table.autosaveTableColumns = true
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        watchWidth()
    }

    private func menu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        return menu
    }

    var nameColumn: Int? {
        let index = table.column(withIdentifier: FileColumn.name.identifier)
        return index >= 0 ? index : nil
    }

    func index(of row: FileRow?) -> Int? {
        row.flatMap { rowIndex[$0.id] }
    }

    // MARK: The browser's state in

    func apply(_ state: FileTableState) {
        latest = state
        // A reload under a name being typed would take the field away.
        guard renaming == nil else {
            pending = state
            return
        }
        applying = true
        defer { applying = false }
        if state.rows != rows {
            rows = state.rows
            rowIndex = Dictionary(rows.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
            table.reloadData()
        }
        if state.path != path {
            path = state.path
            if !rows.isEmpty { table.scrollRowToVisible(0) }
        }
        let sort = NSSortDescriptor(key: state.sort.key.rawValue, ascending: state.sort.ascending)
        if table.sortDescriptors != [sort] { table.sortDescriptors = [sort] }
        let selected = IndexSet(state.selection.compactMap { rowIndex[$0] })
        if selected != table.selectedRowIndexes { table.selectRowIndexes(selected, byExtendingSelection: false) }
        if let target = state.scrollTarget { scroll(to: target) }
        look.show(state.shown)
    }

    /// Quick Look's panel goes with the list: put away when the list leaves its window, and back when it is in one again.
    func movedToWindow() {
        look.show(table.window == nil ? nil : latest?.shown)
    }

    /// A row a followed path selected, brought into view once, and the browser told it was.
    private func scroll(to target: FileScrollTarget) {
        if let index = rowIndex[target.rowID] { table.scrollRowToVisible(index) }
        let model = model
        Task { @MainActor in
            if model.scrollTarget == target { model.scrollTarget = nil }
        }
    }

    // MARK: Data and cells

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, let column = FileColumn(tableColumn.identifier), rows.indices.contains(row) else {
            return nil
        }
        let item = rows[row]
        if column == .name {
            let reused = tableView.makeView(withIdentifier: FileNameCell.reuse, owner: nil) as? FileNameCell
            let cell = reused ?? FileNameCell()
            cell.show(item, icon: icon(for: item), recorder: recorder)
            return cell
        }
        let reused = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? FileTextCell
        let cell = reused ?? FileTextCell(column)
        let texts = switch column {
        case .modified: dates.texts(for: item.modified)
        case .size: [item.sizeText]
        case .kind: [item.kindText]
        case .permissions: [model.permissionsText(item)]
        case .name: [item.displayName]
        }
        cell.show(texts, for: item, recorder: recorder)
        return cell
    }

    /// The Finder's icon for the row's kind, as its name says.
    func icon(for row: FileRow) -> NSImage {
        let type = FileTypes.type(of: row.name, kind: row.iconKind)
        if let known = icons[type.identifier] { return known }
        let image = NSWorkspace.shared.icon(for: type)
        icons[type.identifier] = image
        return image
    }

    /// Typing a name selects the row it starts, as in the Finder.
    func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
        guard tableColumn?.identifier == FileColumn.name.identifier, rows.indices.contains(row) else { return nil }
        return rows[row].displayName
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !applying else { return }
        model.selection = Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].id : nil })
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard !applying, let first = tableView.sortDescriptors.first,
              let key = first.key.flatMap(FileSortKey.init(rawValue:)) else { return }
        model.sort = FileSort(key: key, ascending: first.ascending)
    }

    /// Out to the Finder, or wherever it is dropped, as a file promise kept as the Finder asks for it.
    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard renaming == nil, rows.indices.contains(row) else { return nil }
        return FileDragPromise(row: rows[row], model: model)
    }

    // MARK: Keys and actions

    /// The Finder's keys: Space looks, Return renames, ⌘↓ or ⌘O opens, ⌘↑ goes up, ⌘⌫ deletes, Escape stops a look. The arrows,
    /// and a name typed to select, are the table's own.
    func handleKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if flags == .command { return handleCommand(event) }
        guard flags.isEmpty else { return false }
        if event.specialKey == .carriageReturn || event.specialKey == .enter {
            if let row = single { beginRename(row) }
            return true
        }
        if event.charactersIgnoringModifiers == " " {
            if !event.isARepeat { model.toggleQuickLook(foldersToo: true) }
            return true
        }
        if event.keyCode == 53, model.quickLook.state != nil {
            model.quickLook.end()
            return true
        }
        return false
    }

    private func handleCommand(_ event: NSEvent) -> Bool {
        switch event.specialKey {
        case .downArrow?: openSelection()
        case .upArrow?: model.goUp()
        case .delete?: deleteSelection()
        default:
            guard event.charactersIgnoringModifiers == "o" else { return false }
            openSelection()
        }
        return true
    }

    private var single: FileRow? {
        let selected = model.selectedRows
        return selected.count == 1 ? selected.first : nil
    }

    private func openSelection() {
        guard let row = single else { return NSSound.beep() }
        open(row)
    }

    func open(_ row: FileRow) {
        model.quickLook.end()
        model.open(row)
    }

    @objc private func openClicked(_ sender: Any?) {
        let clicked = table.clickedRow
        guard rows.indices.contains(clicked) else { return }
        open(rows[clicked])
    }

    /// Asks first, as every delete here does. The look ends, so that the question has the keyboard.
    func deleteSelection() {
        let selected = model.selectedRows
        guard !selected.isEmpty else { return NSSound.beep() }
        model.quickLook.end()
        model.requestDelete(selected)
    }

    /// Quick Look from a row's menu: that row selected and looked at.
    func lookAt(_ row: FileRow) {
        if let index = rowIndex[row.id] { table.selectRowIndexes([index], byExtendingSelection: false) }
        model.beginQuickLook(row)
    }
}
/// A date as the Finder's list writes it, "Today at 11:30" or "12 Nov 2026 at 11:30", and shorter for a narrow column.
@MainActor
final class FileDates {
    private let formatters: [DateFormatter] = [
        (DateFormatter.Style.long, DateFormatter.Style.short), (.medium, .short), (.short, .short), (.short, .none)
    ].map { date, time in
        let formatter = DateFormatter()
        formatter.dateStyle = date
        formatter.timeStyle = time
        formatter.doesRelativeDateFormatting = true
        return formatter
    }

    func texts(for date: Date?) -> [String] {
        guard let date else { return ["--"] }
        return formatters.map { $0.string(from: date) }
    }
}
#endif
