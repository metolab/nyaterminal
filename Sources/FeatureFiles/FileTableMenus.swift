#if canImport(AppKit)
import AppKit
import Transfers

/// The table's two menus, made as each opens: a row's, for what was clicked, and the header's, for which columns show.
extension FileTableController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if menu === table.headerView?.menu {
            fillColumns(menu)
        } else {
            fillRow(menu)
        }
    }

    /// What a right click acts on: the selection, if it was on a selected row, or else that row alone, as in the Finder.
    private var clickedRows: [FileRow] {
        let clicked = table.clickedRow
        guard rows.indices.contains(clicked) else { return [] }
        guard table.selectedRowIndexes.contains(clicked) else { return [rows[clicked]] }
        return table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0] : nil }
    }

    private func fillRow(_ menu: NSMenu) {
        let targets = clickedRows
        guard !targets.isEmpty else { return fillBackground(menu) }
        let single = targets.count == 1 ? targets.first : nil
        if let row = single {
            menu.addItem(ActionItem(L10n.text("files.open"), "files.menu.open") { [weak self] in self?.open(row) })
            if !row.isDirectory {
                menu.addItem(ActionItem(L10n.text("files.quickLook"), "files.menu.quickLook") { [weak self] in
                    self?.lookAt(row)
                })
                menu.addItem(ActionItem(L10n.text("files.preview"), "files.menu.preview") { [weak self] in
                    self?.model.beginPreview(row)
                })
            }
            menu.addItem(.separator())
        }
        menu.addItem(ActionItem(L10n.text("files.download"), "files.menu.download") { [weak self] in
            self?.download(targets)
        })
        if let row = single {
            menu.addItem(ActionItem(L10n.text("files.rename"), "files.menu.rename") { [weak self] in
                self?.beginRename(row)
            })
        }
        menu.addItem(.separator())
        menu.addItem(ActionItem(L10n.text("files.delete"), "files.menu.delete") { [weak self] in
            self?.model.requestDelete(targets)
        })
    }

    /// The list's empty part, as the Finder's: what is done here, and how it is shown. What the panel's header menu had.
    private func fillBackground(_ menu: NSMenu) {
        guard model.path != nil else { return }
        menu.addItem(ActionItem(L10n.text("files.newFolder"), "files.newFolder") { [weak self] in
            self?.model.beginNewFolder()
        })
        menu.addItem(ActionItem(L10n.text("files.upload"), "files.upload") { [weak self] in self?.upload() })
        menu.addItem(.separator())
        menu.addItem(submenu(L10n.text("files.sortBy"), "files.sortBy", sortItems()))
        let hidden = ActionItem(L10n.text("files.showHidden"), "files.showHidden") { [weak self] in
            self?.model.showHidden.toggle()
        }
        hidden.state = model.showHidden ? .on : .off
        menu.addItem(hidden)
        menu.addItem(.separator())
        menu.addItem(submenu(L10n.text("files.conflicts"), "files.conflicts", conflictItems()))
    }

    private func sortItems() -> [NSMenuItem] {
        let keys: [(FileSortKey, String)] = [
            (.name, L10n.text("files.sort.name")), (.size, L10n.text("files.sort.size")),
            (.modified, L10n.text("files.sort.modified"))
        ]
        var items: [NSMenuItem] = keys.map { key, title in
            let item = ActionItem(title, "files.sort.\(key.rawValue)") { [weak self] in self?.model.sort.key = key }
            item.state = model.sort.key == key ? .on : .off
            return item
        }
        items.append(.separator())
        let ascending = ActionItem(L10n.text("files.sort.ascending"), "files.sort.ascending") { [weak self] in
            self?.model.sort.ascending.toggle()
        }
        ascending.state = model.sort.ascending ? .on : .off
        items.append(ascending)
        return items
    }

    private func conflictItems() -> [NSMenuItem] {
        let policies: [(ConflictPolicy, String)] = [
            (.ask, "ask"), (.skip, "skip"), (.overwrite, "overwrite"), (.keepBoth, "keepBoth")
        ]
        return policies.map { policy, name in
            let item = ActionItem(Self.title(of: policy), "files.conflicts.\(name)") { [weak self] in
                self?.model.conflictPolicy = policy
            }
            item.state = model.conflictPolicy == policy ? .on : .off
            return item
        }
    }

    private static func title(of policy: ConflictPolicy) -> String {
        switch policy {
        case .ask: L10n.text("files.conflicts.ask")
        case .skip: L10n.text("files.conflicts.skip")
        case .overwrite: L10n.text("files.conflicts.overwrite")
        case .keepBoth: L10n.text("files.conflicts.keepBoth")
        }
    }

    private func submenu(_ title: String, _ identifier: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.setAccessibilityIdentifier(identifier)
        let menu = NSMenu(title: title)
        items.forEach(menu.addItem)
        item.submenu = menu
        return item
    }

    /// Every column but the name's, ticked where it shows.
    private func fillColumns(_ menu: NSMenu) {
        for column in table.tableColumns {
            guard let kind = FileColumn(column.identifier), kind != .name else { continue }
            let item = ActionItem(kind.title, "files.columns.\(kind.rawValue)") { [weak self] in
                column.isHidden.toggle()
                self?.fitNameColumn()
            }
            item.state = column.isHidden ? .off : .on
            menu.addItem(item)
        }
    }
}

/// The name takes the room the other columns leave, as the Finder's does, so that a panel as narrow as this one still shows every
/// column. AppKit's table only ever widens its first column into room to spare, and left it as wide as it was in a narrow panel.
extension FileTableController {
    func watchWidth() {
        scroll.contentView.postsFrameChangedNotifications = true
        let center = NotificationCenter.default
        let (clip, resized) = (NSView.frameDidChangeNotification, NSTableView.columnDidResizeNotification)
        center.addObserver(self, selector: #selector(widthChanged), name: clip, object: scroll.contentView)
        center.addObserver(self, selector: #selector(columnResized), name: resized, object: table)
    }

    @objc private func widthChanged(_ notification: Notification) {
        fitNameColumn()
    }

    /// Another column made wider or narrower takes its room from the name, or gives it back.
    @objc private func columnResized(_ notification: Notification) {
        let column = notification.userInfo?["NSTableColumn"] as? NSTableColumn
        if column?.identifier != FileColumn.name.identifier { fitNameColumn() }
    }

    /// What reads as a name, which the date gives room up to in a narrow panel, saying less (`FileTextCell`).
    private static let comfortableName: CGFloat = 140

    func fitNameColumn() {
        guard !fitting, let name = column(.name) else { return }
        let room = scroll.contentView.bounds.width
        let shown = table.tableColumns.indices.filter { !table.tableColumns[$0].isHidden }
        guard room > 0, let first = shown.first, let last = shown.last else { return }
        fitting = true
        defer { fitting = false }
        // As laid out: the style's margin before the first column, and as much again after the last.
        table.tile()
        let needed = table.rect(ofColumn: last).maxX + table.rect(ofColumn: first).minX
        var width = name.width + room - needed
        if let date = column(.modified), !date.isHidden {
            let ideal = FileColumn.modified.makeColumn().width
            // Short of room the date gives the name some, down to its least; with room to spare it takes it back.
            let change = width < Self.comfortableName
                ? -min(Self.comfortableName - width, date.width - date.minWidth)
                : min(width - Self.comfortableName, max(0, ideal - date.width))
            date.width += change
            width -= change
        }
        width = max(name.minWidth, width.rounded(.down))
        if abs(name.width - width) >= 1 { name.width = width }
    }

    private func column(_ kind: FileColumn) -> NSTableColumn? {
        table.tableColumn(withIdentifier: kind.identifier)
    }
}

/// A menu item that runs what it was made with.
@MainActor
final class ActionItem: NSMenuItem {
    private let run: @MainActor () -> Void

    init(_ title: String, _ identifier: String, run: @escaping @MainActor () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
        setAccessibilityIdentifier(identifier)
    }

    required init(coder: NSCoder) {
        run = {}
        super.init(coder: coder)
    }

    @objc private func fire() {
        run()
    }
}
#endif
