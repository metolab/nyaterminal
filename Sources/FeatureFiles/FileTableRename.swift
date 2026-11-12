#if canImport(AppKit)
import AppKit

/// Renaming in place, as the Finder does on Return: the name becomes a field, with the part before its extension selected so that
/// typing keeps the kind. Return keeps what was typed, Escape takes it back, and a name that cannot be one stays to be put right.
extension FileTableController: NSTextFieldDelegate {
    func beginRename(_ row: FileRow) {
        guard renaming == nil, let index = index(of: row), let column = nameColumn else { return }
        // The field needs the keyboard, which Quick Look's panel has while it is up.
        look.show(nil)
        model.quickLook.end()
        table.selectRowIndexes([index], byExtendingSelection: false)
        table.scrollRowToVisible(index)
        guard let cell = table.view(atColumn: column, row: index, makeIfNecessary: true) as? FileNameCell else {
            return
        }
        renaming = row
        renameCancelled = false
        cell.beginEditing()
        cell.label.delegate = self
        table.editColumn(column, row: index, with: nil, select: true)
        let base = (row.displayName as NSString).deletingPathExtension as NSString
        if !row.isDirectory, base.length > 0, let editor = cell.label.currentEditor() {
            editor.selectedRange = NSRange(location: 0, length: base.length)
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard renaming != nil, selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        renameCancelled = true
        table.window?.makeFirstResponder(table)
        return true
    }

    func control(_ control: NSControl, textShouldEndEditing fieldEditor: NSText) -> Bool {
        guard renaming != nil, !renameCancelled, FileListing.nameIssue(fieldEditor.string) == .invalid else {
            return true
        }
        NSSound.beep()
        return false
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let row = renaming, let field = notification.object as? NSTextField else { return }
        renaming = nil
        let text = field.stringValue
        (field.superview as? FileNameCell)?.endEditing(showing: row.displayName)
        field.delegate = nil
        // Unchanged, or emptied, is no rename. What is shown is safe to show, and can differ from the name it stands for.
        if !renameCancelled, text != row.displayName, FileListing.nameIssue(text) == nil {
            let model = model
            Task { await model.commit(FileNameEntry(purpose: .rename(row), text: text)) }
        }
        renameCancelled = false
        // After Return the keyboard stays with the list, as after a rename in the Finder; a click elsewhere took it there. Once this
        // ends, which a change of responder is part of.
        let movement = (notification.userInfo?["NSTextMovement"] as? Int).flatMap(NSTextMovement.init(rawValue:))
        if movement == .return {
            Task { @MainActor [weak self] in
                guard let self, let window = self.table.window else { return }
                window.makeFirstResponder(self.table)
            }
        }
        if let pending {
            self.pending = nil
            apply(pending)
        }
    }
}
#endif
