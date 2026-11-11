import Domain
import Foundation

/// What a link in a terminal leads to: a page somewhere, or a place on the pane's own machine.
public enum TerminalLink: Hashable, Sendable {
    case web(URL)
    case path(TerminalPathLink)
}

/// A path as a program wrote it, for the machine the program runs on: absolute, from `~`, or relative to where the program is.
/// A line when it ended `:12`, `:12:5`, `:12-20` or `#L12`.
public struct TerminalPathLink: Hashable, Sendable {
    public let path: String
    public let line: Int?

    public init(path: String, line: Int? = nil) {
        self.path = path
        self.line = line
    }
}

/// A path a person followed from a pane: on that pane's machine, from where its program was, if the server said.
public struct TerminalPathRequest: Hashable, Sendable {
    public let machine: MachineID
    public let link: TerminalPathLink
    public let directory: String?

    public init(machine: MachineID, link: TerminalPathLink, directory: String?) {
        self.machine = machine
        self.link = link
        self.directory = directory
    }
}

/// Finding and vetting links in terminal text. Hover and click on a Mac are libghostty's; this is for touch, where
/// nothing hovers, and for deciding what may be opened at all.
public enum TerminalLinks {
    /// Terminal output is untrusted, and these are what it may ask the system to open. A `file:` or an app's own scheme in an
    /// OSC 8 link should not be one tap away from whatever printed it. A path is not opened, only shown in the app's own Files.
    static let openableSchemes: Set<String> = ["http", "https", "mailto", "ftp", "ssh"]

    public static func openable(_ text: String) -> URL? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), openableSchemes.contains(scheme) else { return nil }
        return url
    }

    /// What a link's text leads to, whether libghostty found it (an OSC 8 link's address, or text its pattern matched) or a finger
    /// did. `nil` for what may not be followed: another scheme, or text that is no path.
    public static func classify(_ text: String) -> TerminalLink? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = openable(text) { return .web(url) }
        if let scheme = scheme(of: text) {
            return scheme == "file" ? fileLink(text).map(TerminalLink.path) : nil
        }
        return pathLink(text).map(TerminalLink.path)
    }

    /// A scheme is letters up to the first colon, with no slash before it, so `Sources/a.swift:12` has none.
    private static func scheme(of text: String) -> String? {
        guard let colon = text.firstIndex(of: ":") else { return nil }
        let prefix = text[..<colon]
        let allowed = { (character: Character) in
            character.isASCII && (character.isLetter || character.isNumber || "+.-".contains(character))
        }
        guard let first = prefix.first, first.isASCII, first.isLetter, prefix.allSatisfy(allowed) else { return nil }
        return prefix.lowercased()
    }

    /// A `file:` address names a path on the machine the program runs on, whatever host it says: that is where it was printed.
    private static func fileLink(_ text: String) -> TerminalPathLink? {
        var rest = text.dropFirst("file:".count)
        if rest.hasPrefix("//") {
            rest = rest.dropFirst(2)
            guard let slash = rest.firstIndex(of: "/") else { return nil }
            rest = rest[slash...]
        }
        var fragment = ""
        if let hash = rest.firstIndex(of: "#") {
            fragment = String(rest[hash...])
            rest = rest[..<hash]
        }
        if let query = rest.firstIndex(of: "?") { rest = rest[..<query] }
        guard let path = String(rest).removingPercentEncoding, path.hasPrefix("/") else { return nil }
        return pathLink(path + (fragment.hasPrefix("#L") ? fragment : ""), absolute: true)
    }

    /// A path with what a person or a compiler adds after it taken off: a line, and punctuation that ends a sentence.
    private static func pathLink(_ text: String, absolute: Bool = false) -> TerminalPathLink? {
        var path = Substring(text)
        while let last = path.last, ".,;:!?".contains(last) { path = path.dropLast() }
        var line: Int?
        if let match = path.wholeMatch(of: /(.+?)#L(\d+)(?:-L?\d+)?/) {
            (path, line) = (match.1, Int(match.2))
        } else if let match = path.wholeMatch(of: /(.+?):(\d+)(?::\d+|-\d+)?/) {
            (path, line) = (match.1, Int(match.2))
        }
        // `//` is a network share or a comment, and `$` a variable only the shell knows.
        guard !path.isEmpty, !path.contains("\0"), !path.contains("://"), !path.hasPrefix("//") else { return nil }
        let isPath = path.hasPrefix("/") || path == "~" || path.hasPrefix("~/")
            || (!absolute && path.contains("/") && !path.hasPrefix("~") && !path.hasPrefix("$"))
        guard isPath else { return nil }
        return TerminalPathLink(path: String(path), line: line)
    }

    /// The link at a cell of a screen's text, one line per row as a surface gives it.
    static func link(inScreen screen: String?, row: Int, column: Int) -> TerminalLink? {
        guard let lines = screen?.components(separatedBy: "\n"), lines.indices.contains(row) else { return nil }
        return link(inRow: lines[row], atColumn: column)
    }

    /// The link at a column of one row, counting wide characters as two columns as the grid does. The run of characters a path or
    /// an address can hold around it first, as libghostty's pattern takes it on a Mac, so that `scripts/check.sh` is a path and not
    /// a site called `check.sh`. Then what the system finds, for an address with no scheme.
    static func link(inRow row: String, atColumn column: Int) -> TerminalLink? {
        let characters = Array(row)
        let index = stringOffset(ofColumn: column, in: row)
        if let run = run(in: characters, around: index), let link = classify(run) { return link }
        let types = NSTextCheckingResult.CheckingType.link.rawValue
        guard let detector = try? NSDataDetector(types: types) else { return nil }
        let whole = NSRange(row.startIndex..., in: row)
        for match in detector.matches(in: row, range: whole) {
            guard let range = Range(match.range, in: row), let url = match.url else { continue }
            let start = row.distance(from: row.startIndex, to: range.lowerBound)
            let end = row.distance(from: row.startIndex, to: range.upperBound)
            if (start..<end).contains(index), let scheme = url.scheme?.lowercased(), openableSchemes.contains(scheme) {
                return .web(url)
            }
        }
        return nil
    }

    /// The characters libghostty's pattern lets into a path, around an index: not spaces, quotes, brackets or commas.
    private static func run(in characters: [Character], around index: Int) -> String? {
        func fits(_ character: Character) -> Bool {
            character.isLetter || character.isNumber || "_-.~:/?#@!$&*+;=%".contains(character)
        }
        guard characters.indices.contains(index), fits(characters[index]) else { return nil }
        var start = index
        var end = index
        while start > 0, fits(characters[start - 1]) { start -= 1 }
        while end + 1 < characters.count, fits(characters[end + 1]) { end += 1 }
        return String(characters[start...end])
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
