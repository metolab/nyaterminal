import Foundation

/// A light, line by line syntax colouring for previews: comments, strings, numbers, keywords and type names, by the file's name. Not a
/// parser: it reads each line once, carrying only whether a block comment or a long string is still open, so a big file costs one pass.
/// What it cannot tell stays plain.
public struct SyntaxHighlighter: Sendable {
    public enum Kind: Sendable, Equatable {
        case keyword, string, number, comment, type, tag, attribute
    }

    /// A run of one line's text, and what it is, if anything.
    public struct Segment: Sendable, Equatable {
        public let text: String
        public let kind: Kind?
    }

    public typealias Line = [Segment]

    /// What is still open at the end of a line.
    enum State: Equatable {
        case code
        case blockComment(end: String)
        case longString(end: String)
    }

    let language: SyntaxLanguage

    public init(fileName: String) {
        language = SyntaxLanguage(fileName: fileName)
    }

    /// Whether this file gets any colour at all.
    public var colours: Bool { language.family != .plain }

    public func highlight(_ text: String) -> [Line] {
        var state = State.code
        var lines: [Line] = []
        text.enumerateLines { line, _ in
            lines.append(highlight(line: line, state: &state))
        }
        // `enumerateLines` drops a last empty line, which an editor shows. And text with no newline at all is still one line.
        if text.hasSuffix("\n") || text.isEmpty { lines.append([]) }
        return lines
    }

    func highlight(line: String, state: inout State) -> Line {
        guard language.family != .plain else { return line.isEmpty ? [] : [Segment(text: line, kind: nil)] }
        var scanner = LineScanner(line: line, language: language, state: state)
        scanner.run()
        state = scanner.state
        return scanner.segments
    }

    static func isDigit(_ scalar: Unicode.Scalar) -> Bool { ("0"..."9").contains(scalar) }

    static func isWordStart(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "_" || scalar == "$" || scalar == "@" || CharacterSet.letters.contains(scalar)
    }

    static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "_" || CharacterSet.alphanumerics.contains(scalar)
    }
}

/// One line, from left to right. Each `scan` takes what starts at `index` if it is its kind, and says whether it did.
private struct LineScanner {
    typealias Kind = SyntaxHighlighter.Kind

    let scalars: [Unicode.Scalar]
    let language: SyntaxLanguage
    var state: SyntaxHighlighter.State
    var segments: [SyntaxHighlighter.Segment] = []
    private var plain = String.UnicodeScalarView()
    private var index = 0

    init(line: String, language: SyntaxLanguage, state: SyntaxHighlighter.State) {
        scalars = Array(line.unicodeScalars)
        self.language = language
        self.state = state
    }

    mutating func run() {
        while index < scalars.count {
            if scanOpen() || scanComment() || scanString() || scanMarkup() { continue }
            if scanMarkdown() || scanNumber() || scanWord() { continue }
            plain.append(scalars[index])
            index += 1
        }
        flushPlain()
    }

    // MARK: Kinds

    /// The rest of a block comment or long string from a line before.
    private mutating func scanOpen() -> Bool {
        let (end, kind): (String, Kind)
        switch state {
        case .code: return false
        case .blockComment(let close): (end, kind) = (close, .comment)
        case .longString(let close): (end, kind) = (close, .string)
        }
        let close = find(end, from: index)
        let stop = close.map { $0 + end.unicodeScalars.count } ?? scalars.count
        emit(index..<stop, kind)
        if close != nil { state = .code }
        index = stop
        return true
    }

    /// A block first: Lua's starts as its line comment does.
    private mutating func scanComment() -> Bool {
        if let block = language.blockComment, starts(block.open, at: index) {
            enclose(from: index + block.open.unicodeScalars.count, until: block.close, as: .comment) {
                .blockComment(end: block.close)
            }
            return true
        }
        guard language.lineComments.contains(where: { starts($0, at: index) }) else { return false }
        // `#` after a word or in a parameter, as in `a#b`, `$#` or `${#list}`, is not a shell comment.
        if language.family == .hash, index > 0,
           SyntaxHighlighter.isWordScalar(scalars[index - 1]) || "${".unicodeScalars.contains(scalars[index - 1]) {
            return false
        }
        emit(index..<scalars.count, .comment)
        index = scalars.count
        return true
    }

    private mutating func scanString() -> Bool {
        if let long = language.longStrings.first(where: { starts($0, at: index) }) {
            enclose(from: index + long.unicodeScalars.count, until: long, as: .string) { .longString(end: long) }
            return true
        }
        let quote = scalars[index]
        guard language.quotes.contains(quote), !(quote == "'" && language.apostropheIsWord(scalars, index)) else {
            return false
        }
        var stop = index + 1
        while stop < scalars.count, scalars[stop] != quote {
            stop += scalars[stop] == "\\" ? 2 : 1
        }
        stop = min(stop + 1, scalars.count)
        emit(index..<stop, language.family == .markup ? .attribute : .string)
        index = stop
        return true
    }

    /// A tag's name after `<`, `</`, `<!` or `<?`.
    private mutating func scanMarkup() -> Bool {
        guard language.family == .markup, scalars[index] == "<" else { return false }
        var stop = index + 1
        if stop < scalars.count, "/!?".unicodeScalars.contains(scalars[stop]) { stop += 1 }
        let nameStart = stop
        while stop < scalars.count,
              SyntaxHighlighter.isWordScalar(scalars[stop]) || ":-".unicodeScalars.contains(scalars[stop]) {
            stop += 1
        }
        guard stop > nameStart else { return false }
        plain.append(contentsOf: scalars[index..<nameStart])
        emit(nameStart..<stop, .tag)
        index = stop
        return true
    }

    /// A heading, and code in backticks. Nothing else in Markdown is coloured.
    private mutating func scanMarkdown() -> Bool {
        guard language.family == .markdown else { return false }
        if index == 0, scalars[index] == "#" {
            emit(0..<scalars.count, .keyword)
            index = scalars.count
            return true
        }
        guard scalars[index] == "`" else {
            plain.append(scalars[index])
            index += 1
            return true
        }
        let stop = find("`", from: index + 1).map { $0 + 1 } ?? scalars.count
        emit(index..<stop, .string)
        index = stop
        return true
    }

    /// A number, not one inside a word.
    private mutating func scanNumber() -> Bool {
        guard SyntaxHighlighter.isDigit(scalars[index]),
              index == 0 || !SyntaxHighlighter.isWordScalar(scalars[index - 1]) else { return false }
        var stop = index + 1
        while stop < scalars.count, SyntaxHighlighter.isWordScalar(scalars[stop]) || scalars[stop] == "." {
            stop += 1
        }
        emit(index..<stop, .number)
        index = stop
        return true
    }

    /// A keyword, or a capitalised name as a type where the language has them.
    private mutating func scanWord() -> Bool {
        guard SyntaxHighlighter.isWordStart(scalars[index]) else { return false }
        var stop = index + 1
        while stop < scalars.count,
              SyntaxHighlighter.isWordScalar(scalars[stop]) || (language.family == .lisp && scalars[stop] == "-") {
            stop += 1
        }
        let word = text(index..<stop)
        if language.keywords.contains(word) {
            emit(index..<stop, .keyword)
        } else if language.typesAreCapitalised, word.count > 1, let first = word.unicodeScalars.first,
                  CharacterSet.uppercaseLetters.contains(first) {
            emit(index..<stop, .type)
        } else {
            plain.append(contentsOf: scalars[index..<stop])
        }
        index = stop
        return true
    }

    // MARK: Parts

    /// From `index` to the end of `close` if this line has it, else to the line's end, with `open` left as the state.
    private mutating func enclose(
        from start: Int, until close: String, as kind: Kind, open: () -> SyntaxHighlighter.State
    ) {
        if let end = find(close, from: start) {
            let stop = end + close.unicodeScalars.count
            emit(index..<stop, kind)
            index = stop
        } else {
            emit(index..<scalars.count, kind)
            state = open()
            index = scalars.count
        }
    }

    private mutating func flushPlain() {
        if !plain.isEmpty { segments.append(SyntaxHighlighter.Segment(text: String(plain), kind: nil)) }
        plain = String.UnicodeScalarView()
    }

    private mutating func emit(_ range: Range<Int>, _ kind: Kind) {
        flushPlain()
        segments.append(SyntaxHighlighter.Segment(text: text(range), kind: kind))
    }

    private func text(_ range: Range<Int>) -> String {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars[range])
        return String(view)
    }

    private func starts(_ token: String, at position: Int) -> Bool {
        let token = Array(token.unicodeScalars)
        guard !token.isEmpty, position + token.count <= scalars.count else { return false }
        return scalars[position..<position + token.count].elementsEqual(token)
    }

    private func find(_ token: String, from position: Int) -> Int? {
        (position..<max(position, scalars.count)).first { starts(token, at: $0) }
    }
}
