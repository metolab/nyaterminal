import Foundation

/// Finding and vetting links in terminal text. Hover and click on a Mac are libghostty's; this is for touch, where
/// nothing hovers, and for deciding what may be opened at all.
public enum TerminalLinks {
    /// Terminal output is untrusted, and these are what it may ask to open. A `file:` or an app's own scheme in an OSC 8
    /// link should not be one tap away from whatever printed it.
    static let openableSchemes: Set<String> = ["http", "https", "mailto", "ftp", "ssh"]

    public static func openable(_ text: String) -> URL? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), openableSchemes.contains(scheme) else { return nil }
        return url
    }

    /// The link at a cell of a screen's text, one line per row as a surface gives it.
    static func link(inScreen screen: String?, row: Int, column: Int) -> URL? {
        guard let lines = screen?.components(separatedBy: "\n"), lines.indices.contains(row) else { return nil }
        return link(inRow: lines[row], atColumn: column)
    }

    /// The link at a column of one row, counting wide characters as two columns as the grid does.
    static func link(inRow row: String, atColumn column: Int) -> URL? {
        let types = NSTextCheckingResult.CheckingType.link.rawValue
        guard let detector = try? NSDataDetector(types: types) else { return nil }
        let index = stringOffset(ofColumn: column, in: row)
        let whole = NSRange(row.startIndex..., in: row)
        for match in detector.matches(in: row, range: whole) {
            guard let range = Range(match.range, in: row), let url = match.url else { continue }
            let start = row.distance(from: row.startIndex, to: range.lowerBound)
            let end = row.distance(from: row.startIndex, to: range.upperBound)
            if (start..<end).contains(index), let scheme = url.scheme?.lowercased(), openableSchemes.contains(scheme) {
                return url
            }
        }
        return nil
    }

    private static func stringOffset(ofColumn column: Int, in row: String) -> Int {
        var width = 0
        for (offset, character) in row.enumerated() {
            width += character.isWideInTerminal ? 2 : 1
            if width > column { return offset }
        }
        return row.count
    }
}

private extension Character {
    /// East Asian wide and fullwidth, near enough for finding a link on a row.
    var isWideInTerminal: Bool {
        guard let scalar = unicodeScalars.first?.value else { return false }
        return (0x1100...0x115F).contains(scalar) || (0x2E80...0xA4CF).contains(scalar)
            || (0xAC00...0xD7A3).contains(scalar) || (0xF900...0xFAFF).contains(scalar)
            || (0xFE30...0xFE6F).contains(scalar) || (0xFF00...0xFF60).contains(scalar)
            || (0xFFE0...0xFFE6).contains(scalar) || (0x1F300...0x1FAFF).contains(scalar)
            || (0x20000...0x3FFFD).contains(scalar)
    }
}
