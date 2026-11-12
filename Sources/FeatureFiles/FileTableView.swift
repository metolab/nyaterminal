#if canImport(AppKit)
import AppKit
import DesignSystem
import Quartz

/// A Mac's file list, as the Finder's list view is: AppKit's own table, so that it is a responder like the Finder's. It keeps the
/// keyboard where it was clicked, selects by a name typed, and is Quick Look's controller, as the panel finds one, through the
/// responder chain: so the panel's keys it does not use come back here, and the arrows move through the list while it is up.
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

    /// ⌘⌫ from the menu bar, whose Delete gives what has the keyboard the first go (`AppCommandActions.deleteSelectedFiles`). Only
    /// with the list's own keyboard: a name being typed in it is not the file to delete.
    @objc(nyaDeleteSelectedFiles:) func deleteSelectedFiles(_ sender: Any?) {
        guard window?.firstResponder === self else { return }
        controller?.deleteSelection()
    }

    nonisolated override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        MainActor.assumeIsolated { controller != nil }
    }

    nonisolated override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { controller?.look.beginControl(panel) }
    }

    nonisolated override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { controller?.look.endControl() }
    }
}

/// The table's columns, as the Finder's list has them. Kind and permissions are there, hidden until the header's menu shows them.
enum FileColumn: String, CaseIterable {
    case name, modified, size, kind, permissions

    var identifier: NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier("files.column.\(rawValue)") }

    init?(_ identifier: NSUserInterfaceItemIdentifier) {
        guard let found = Self.allCases.first(where: { $0.identifier == identifier }) else { return nil }
        self = found
    }

    var title: String {
        switch self {
        case .name: L10n.text("files.column.name")
        case .modified: L10n.text("files.column.modified")
        case .size: L10n.text("files.column.size")
        case .kind: L10n.text("files.column.kind")
        case .permissions: L10n.text("files.column.permissions")
        }
    }

    /// The model's sort for the columns that sort, by `FileSortKey`'s names.
    var sortKey: FileSortKey? {
        switch self {
        case .name: .name
        case .modified: .modified
        case .size: .size
        case .kind, .permissions: nil
        }
    }

    @MainActor func makeColumn() -> NSTableColumn {
        let column = NSTableColumn(identifier: identifier)
        column.title = title
        let (least, ideal): (CGFloat, CGFloat) = switch self {
        case .name: (80, 220)
        case .modified: (70, 130)
        case .size: (50, 64)
        case .kind: (60, 110)
        case .permissions: (80, 90)
        }
        column.minWidth = least
        column.width = ideal
        column.isHidden = self == .kind || self == .permissions
        if let sortKey { column.sortDescriptorPrototype = NSSortDescriptor(key: sortKey.rawValue, ascending: true) }
        if self == .size { column.headerCell.alignment = .right }
        return column
    }
}

/// A row's name and the Finder's icon for its kind. Renamed in place, as the Finder's is.
final class FileNameCell: NSTableCellView {
    static let reuse = NSUserInterfaceItemIdentifier("files.cell.name")
    let label = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    /// What it told a scripted run's recorder it shows, taken back when it is used for another row.
    private var reported: String?

    init() {
        super.init(frame: .zero)
        identifier = Self.reuse
        icon.imageScaling = .scaleProportionallyUpOrDown
        label.lineBreakMode = .byTruncatingMiddle
        label.font = .systemFont(ofSize: NSFont.systemFontSize)
        label.cell?.isScrollable = false
        for view in [icon, label] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        imageView = icon
        textField = label
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            label.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func show(_ row: FileRow, icon image: NSImage, recorder: FrameRecorder?) {
        icon.image = image
        label.stringValue = row.displayName
        let name = "files.row.\(row.displayName)"
        setAccessibilityIdentifier(name)
        if let reported, reported != name { recorder?.unregister(reported, self) }
        recorder?.register(name, self)
        reported = name
    }

    /// A field to type in, where the name was.
    func beginEditing() {
        label.isEditable = true
        label.isBordered = true
        label.drawsBackground = true
        label.backgroundColor = .textBackgroundColor
    }

    func endEditing(showing name: String) {
        label.isEditable = false
        label.isBordered = false
        label.drawsBackground = false
        label.stringValue = name
    }

    /// Where its icon is on the screen, for Quick Look's panel to zoom from and back to.
    var iconFrameOnScreen: NSRect? {
        guard let window else { return nil }
        return window.convertToScreen(icon.convert(icon.bounds, to: nil))
    }
}

/// One line of text: when, how big, what kind, and what may be done to it.
final class FileTextCell: NSTableCellView {
    let label = NSTextField(labelWithString: "")
    private var reported: String?
    private var choices: [String] = []

    init(_ column: FileColumn) {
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
            label.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    /// Its text, longest first: the first that fits is shown, as the Finder shortens a date in a narrow column. For a scripted run,
    /// where it is, as `files.<column>.<row's name>`, so that a column cut off by the panel's edge is seen to be.
    func show(_ texts: [String], for row: FileRow, recorder: FrameRecorder?) {
        choices = texts
        pickText()
        guard let recorder, let column = identifier.flatMap(FileColumn.init) else { return }
        let name = "files.\(column.rawValue).\(row.displayName)"
        if let reported, reported != name { recorder.unregister(reported, self) }
        recorder.register(name, self)
        reported = name
    }

    override func layout() {
        super.layout()
        pickText()
    }

    private func pickText() {
        let room = bounds.width - 4
        let attributes: [NSAttributedString.Key: Any] = [.font: label.font ?? NSFont.systemFont(ofSize: 0)]
        let fits = choices.first { ($0 as NSString).size(withAttributes: attributes).width <= room }
        let text = fits ?? choices.last ?? ""
        if label.stringValue != text { label.stringValue = text }
    }
}
#endif
