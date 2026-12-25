import CoreText
import Foundation
import SwiftUI

#if canImport(AppKit)
import AppKit
public typealias PlatformColor = NSColor
public typealias PlatformFont = NSFont
#elseif canImport(UIKit)
import UIKit
public typealias PlatformColor = UIColor
public typealias PlatformFont = UIFont
#endif

/// Multi-line stateful syntax highlighter supporting 25+ languages, adaptive Light/Dark editor palettes,
/// fast `NSAttributedString` output (for macOS `NSTextView` at 120fps), and SwiftUI `AttributedString`
/// output (for Markdown fenced code blocks, iOS, and single-line highlights).
public enum SyntaxHighlighter {
    private struct Palette {
        let plain: PlatformColor
        let keyword: PlatformColor
        let string: PlatformColor
        let comment: PlatformColor
        let number: PlatformColor
        let type: PlatformColor
        let property: PlatformColor
        let attribute: PlatformColor
        let diffAdded: PlatformColor
        let diffRemoved: PlatformColor
        let diffHunk: PlatformColor
        let heading: PlatformColor

        static let dark = Palette(
            plain: makeColor(0xD8, 0xDA, 0xDD),
            keyword: makeColor(0xC7, 0x92, 0xEA),
            string: makeColor(0x98, 0xDB, 0x98),
            comment: makeColor(0x7C, 0x85, 0x94),
            number: makeColor(0xF2, 0xB8, 0x80),
            type: makeColor(0x6C, 0xCF, 0xD8),
            property: makeColor(0x82, 0xB8, 0xF8),
            attribute: makeColor(0xE5, 0xC0, 0x7B),
            diffAdded: makeColor(0x7F, 0xC9, 0x7F),
            diffRemoved: makeColor(0xF0, 0x71, 0x6B),
            diffHunk: makeColor(0x6C, 0xB0, 0xF2),
            heading: makeColor(0x6C, 0xB0, 0xF2)
        )

        static let light = Palette(
            plain: makeColor(0x1F, 0x23, 0x28),
            keyword: makeColor(0x82, 0x38, 0xB5),
            string: makeColor(0x11, 0x63, 0x29),
            comment: makeColor(0x6E, 0x77, 0x81),
            number: makeColor(0x9A, 0x4A, 0x00),
            type: makeColor(0x0A, 0x6E, 0x7D),
            property: makeColor(0x05, 0x50, 0xAE),
            attribute: makeColor(0x95, 0x38, 0x00),
            diffAdded: makeColor(0x1A, 0x7F, 0x37),
            diffRemoved: makeColor(0xCF, 0x22, 0x2E),
            diffHunk: makeColor(0x09, 0x69, 0xDA),
            heading: makeColor(0x05, 0x50, 0xAE)
        )

        private static func makeColor(_ r: Int, _ g: Int, _ b: Int) -> PlatformColor {
            PlatformColor(
                red: CGFloat(r) / 255.0,
                green: CGFloat(g) / 255.0,
                blue: CGFloat(b) / 255.0,
                alpha: 1.0
            )
        }
    }

    private static let shellKeywords: Set<String> = [
        "if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while", "until",
        "case", "esac", "function", "export", "local", "readonly", "return", "exit", "set",
        "unset", "echo", "printf", "source", "true", "false", "shift", "trap", "exec",
    ]

    private static let cLikeKeywords: Set<String> = [
        "if", "else", "switch", "case", "default", "for", "while", "do", "break", "continue",
        "return", "struct", "union", "enum", "typedef", "const", "static", "extern", "volatile",
        "inline", "sizeof", "void", "char", "short", "int", "long", "float", "double", "signed",
        "unsigned", "bool", "true", "false", "NULL", "nullptr", "class", "public", "private",
        "protected", "namespace", "using", "template", "typename", "virtual", "override", "auto",
        "constexpr", "noexcept", "new", "delete", "try", "catch", "throw", "include", "define",
        "ifdef", "ifndef", "endif", "pragma", "final", "explicit", "operator", "friend",
    ]

    private static let jsKeywords: Set<String> = [
        "function", "const", "let", "var", "export", "import", "from", "default", "interface",
        "type", "class", "extends", "implements", "if", "else", "switch", "case", "for", "of",
        "in", "while", "do", "break", "continue", "return", "async", "await", "try", "catch",
        "finally", "throw", "new", "typeof", "instanceof", "keyof", "void", "delete",
        "true", "false", "null", "undefined", "this", "super", "as", "readonly", "enum",
        "public", "private", "protected", "static", "abstract", "satisfies", "infer",
    ]

    private static let javaKotlinKeywords: Set<String> = [
        "package", "import", "class", "interface", "object", "enum", "struct", "record", "sealed",
        "data", "fun", "val", "var", "void", "public", "private", "protected", "internal", "open",
        "final", "abstract", "static", "override", "companion", "suspend", "inline", "lateinit",
        "if", "else", "when", "switch", "case", "default", "for", "while", "do", "break", "continue",
        "return", "try", "catch", "finally", "throw", "throws", "new", "this", "super", "is", "as",
        "in", "true", "false", "null", "extends", "implements", "synchronized", "volatile",
    ]

    private static let languageKeywords: [String: Set<String>] = [
        "rs": ["fn", "let", "mut", "pub", "struct", "enum", "impl", "trait", "for", "in", "if", "else", "match", "while", "loop", "return", "async", "await", "use", "mod", "crate", "self", "Self", "const", "static", "where", "type", "unsafe", "true", "false", "Some", "None", "Ok", "Err", "move", "ref", "as", "break", "continue", "dyn", "extern", "super"],
        "swift": ["func", "let", "var", "public", "private", "internal", "fileprivate", "open", "struct", "class", "enum", "protocol", "extension", "if", "else", "guard", "switch", "case", "default", "for", "in", "while", "repeat", "return", "async", "await", "throws", "rethrows", "try", "catch", "throw", "import", "self", "Self", "init", "deinit", "true", "false", "nil", "actor", "some", "any", "final", "static", "override", "weak", "unowned", "defer", "where", "typealias", "associatedtype", "inout", "mutating", "nonmutating", "nonisolated", "isolated", "consuming", "borrowing", "sending", "convenience", "required", "lazy", "break", "continue", "fallthrough"],
        "ts": jsKeywords, "tsx": jsKeywords, "js": jsKeywords, "jsx": jsKeywords, "mjs": jsKeywords, "cjs": jsKeywords,
        "py": ["def", "class", "import", "from", "as", "if", "elif", "else", "for", "in", "while", "return", "yield", "async", "await", "with", "try", "except", "finally", "raise", "pass", "break", "continue", "True", "False", "None", "lambda", "and", "or", "not", "is", "global", "nonlocal", "match", "case", "del", "assert"],
        "pyi": ["def", "class", "import", "from", "as", "if", "else", "pass", "True", "False", "None", "TypeVar", "Protocol", "Union", "Optional"],
        "go": ["func", "package", "import", "type", "struct", "interface", "var", "const", "if", "else", "switch", "case", "default", "for", "range", "return", "go", "defer", "chan", "select", "map", "true", "false", "nil", "break", "continue", "fallthrough", "goto"],
        "sh": shellKeywords, "bash": shellKeywords, "zsh": shellKeywords, "fish": shellKeywords,
        "c": cLikeKeywords, "h": cLikeKeywords, "cc": cLikeKeywords, "cpp": cLikeKeywords, "cxx": cLikeKeywords, "hpp": cLikeKeywords, "m": cLikeKeywords, "mm": cLikeKeywords, "metal": cLikeKeywords, "glsl": cLikeKeywords,
        "java": javaKotlinKeywords, "kt": javaKotlinKeywords, "kts": javaKotlinKeywords,
        "rb": ["def", "end", "class", "module", "if", "elsif", "else", "unless", "case", "when", "while", "until", "for", "in", "do", "begin", "rescue", "ensure", "raise", "return", "yield", "self", "super", "true", "false", "nil", "and", "or", "not", "require", "require_relative", "include", "extend", "attr_reader", "attr_writer", "attr_accessor"],
        "zig": ["const", "var", "fn", "pub", "struct", "enum", "union", "error", "if", "else", "switch", "while", "for", "return", "try", "catch", "defer", "errdefer", "comptime", "inline", "extern", "true", "false", "null", "undefined", "and", "or", "break", "continue"],
        "lua": ["function", "local", "end", "if", "then", "elseif", "else", "for", "in", "while", "repeat", "until", "do", "return", "break", "true", "false", "nil", "and", "or", "not"],
        "json": ["true", "false", "null"], "jsonc": ["true", "false", "null"], "json5": ["true", "false", "null"],
        "yaml": ["true", "false", "null", "yes", "no", "on", "off"], "yml": ["true", "false", "null", "yes", "no", "on", "off"],
        "toml": ["true", "false"],
        "sql": ["SELECT", "FROM", "WHERE", "INSERT", "INTO", "VALUES", "UPDATE", "SET", "DELETE", "CREATE", "DROP", "ALTER", "TABLE", "INDEX", "VIEW", "PRIMARY", "KEY", "FOREIGN", "REFERENCES", "JOIN", "LEFT", "RIGHT", "INNER", "OUTER", "FULL", "ON", "ORDER", "BY", "GROUP", "HAVING", "LIMIT", "OFFSET", "AS", "AND", "OR", "NOT", "IN", "IS", "NULL", "DISTINCT", "UNION", "ALL", "CASE", "WHEN", "THEN", "ELSE", "END", "BEGIN", "COMMIT", "ROLLBACK", "select", "from", "where", "insert", "into", "values", "update", "set", "delete", "create", "drop", "alter", "table", "index", "primary", "key", "join", "left", "right", "inner", "on", "order", "by", "group", "limit", "as", "and", "or", "not", "in", "is", "null"],
        "dockerfile": ["FROM", "RUN", "CMD", "LABEL", "EXPOSE", "ENV", "ADD", "COPY", "ENTRYPOINT", "VOLUME", "USER", "WORKDIR", "ARG", "ONBUILD", "STOPSIGNAL", "HEALTHCHECK", "SHELL", "AS"],
        "css": ["important", "media", "supports", "keyframes", "import", "from", "to", "var", "calc", "rgb", "rgba", "hsl", "none", "auto", "inherit", "initial", "flex", "grid", "block", "inline", "relative", "absolute", "fixed", "sticky"],
        "scss": ["import", "use", "forward", "mixin", "include", "extend", "if", "else", "for", "each", "while", "return", "function", "media", "keyframes", "important"],
    ]

    private static let hashCommentExts: Set<String> = [
        "py", "pyi", "sh", "bash", "zsh", "fish", "yml", "yaml", "toml", "ini", "cfg", "conf",
        "rb", "env", "dockerfile", "makefile", "mk", "cmake", "pl", "r", "jl", "nix", "tf", "hcl",
    ]

    private static let slashBlockCommentExts: Set<String> = [
        "rs", "swift", "ts", "tsx", "js", "jsx", "mjs", "cjs", "go", "c", "h", "cc", "cpp", "cxx",
        "hpp", "m", "mm", "java", "kt", "kts", "css", "scss", "less", "jsonc", "json5", "sql",
        "metal", "glsl", "php", "proto", "dart", "scala",
    ]

    private static let htmlLikeExts: Set<String> = [
        "html", "htm", "xhtml", "xml", "plist", "svg", "vue", "svelte", "astro",
    ]

    // MARK: - Single-Line & Block SwiftUI API

    public static func highlight(line: String, fileExtension: String, isDark: Bool = true) -> AttributedString {
        let attr = highlightDocument(
            line,
            fileExtension: fileExtension,
            isDark: isDark,
            fontSize: 12,
            fontName: nil
        )
        return toSwiftUIAttributedString(attr)
    }

    /// Highlights a fenced code block for Markdown rendering or iOS display, preserving all foreground colors
    /// as native `SwiftUI.Color` attributes (avoiding `AttributedString(_:including: \.swiftUI)` dropping `NSColor`/`UIColor`).
    public static func highlightBlock(
        _ code: String,
        language: String,
        isDark: Bool,
        fontSize: CGFloat = 12.5
    ) -> AttributedString {
        let ext = normalizeLanguage(language)
        let ns = highlightDocument(
            code,
            fileExtension: ext,
            isDark: isDark,
            fontSize: fontSize,
            fontName: nil
        )
        return toSwiftUIAttributedString(ns)
    }

    private static func toSwiftUIAttributedString(_ ns: NSAttributedString) -> AttributedString {
        let str = ns.string
        var result = AttributedString(str)
        let fullRange = NSRange(location: 0, length: (str as NSString).length)
        guard fullRange.length > 0 else { return result }

        ns.enumerateAttribute(.foregroundColor, in: fullRange, options: []) { value, nsRange, _ in
            guard let color = value as? PlatformColor,
                  let swiftRange = Range(nsRange, in: str),
                  let attrStart = AttributedString.Index(swiftRange.lowerBound, within: result),
                  let attrEnd = AttributedString.Index(swiftRange.upperBound, within: result)
            else { return }
            #if canImport(AppKit)
            result[attrStart..<attrEnd].foregroundColor = Color(nsColor: color)
            #elseif canImport(UIKit)
            result[attrStart..<attrEnd].foregroundColor = Color(uiColor: color)
            #endif
        }
        return result
    }

    // MARK: - Full Document Multi-Line NSAttributedString Highlighter

    /// Cap total tokenized characters per document so huge files stay instantaneous.
    public static let maxTokenizeUTF16: Int = 512 * 1024

    /// Cap per-line tokenization length (similar to VS Code's `maxTokenizationLineLength`).
    /// Prevents minified/single-line files from producing tens of thousands of attribute runs on one
    /// paragraph, which causes catastrophic O(N²) layout stalls in CoreText / TextKit 1.
    public static let maxLineTokenizeUTF16: Int = 8 * 1024

    public static func highlightDocument(
        _ text: String,
        fileExtension: String,
        isDark: Bool,
        fontSize: CGFloat = 13,
        fontName: String? = nil
    ) -> NSAttributedString {
        let ext = normalizeLanguage(fileExtension)
        let palette = isDark ? Palette.dark : Palette.light
        let font = resolvePreviewFont(size: fontSize, name: fontName)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineHeightMultiple = 1.28

        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: palette.plain,
            .paragraphStyle: paragraph,
        ]
        let out = NSMutableAttributedString(string: text, attributes: baseAttrs)

        let nsText = text as NSString
        guard nsText.length > 0 else { return out }

        let keywords = languageKeywords[ext] ?? []
        let allowHashComments = hashCommentExts.contains(ext)
        let allowBlockComments = slashBlockCommentExts.contains(ext)
        let isHTML = htmlLikeExts.contains(ext)
        let isDiff = (ext == "diff" || ext == "patch")
        let isMarkdown = (ext == "md" || ext == "markdown" || ext == "mdown" || ext == "mkd" || ext == "mdx")
        let isJSON = (ext == "json" || ext == "jsonc" || ext == "json5")
        let isYAML = (ext == "yaml" || ext == "yml")
        let isTOML = (ext == "toml")

        var inBlockComment = false
        var inHTMLComment = false
        var inTripleQuote: Character? = nil

        var lineStart = 0
        let totalLen = min(nsText.length, maxTokenizeUTF16)

        out.beginEditing()
        defer { out.endEditing() }

        while lineStart < totalLen {
            var lineEnd = lineStart
            var contentsEnd = lineStart
            nsText.getLineStart(nil, end: &lineEnd, contentsEnd: &contentsEnd, for: NSRange(location: lineStart, length: 0))
            let lineLen = contentsEnd - lineStart

            // Empty lines preserve multi-line comment / triple-quote state.
            if lineLen <= 0 {
                lineStart = lineEnd
                continue
            }

            // Guard against ultra-long lines (e.g. minified JSON/JS/base64) — never allocate a huge
            // substring or emit thousands of color runs onto a single TextKit paragraph, and never let
            // a single giant line bypass `maxTokenizeUTF16`. Clear multi-line states so a closing
            // delimiter inside the skipped line can never poison the remainder of the document.
            if lineLen > maxLineTokenizeUTF16 {
                inBlockComment = false
                inHTMLComment = false
                inTripleQuote = nil
                lineStart = lineEnd
                continue
            }

            let lineRange = NSRange(location: lineStart, length: lineLen)
            let lineStr = nsText.substring(with: lineRange)

            if isDiff {
                applyDiffLine(lineStr, lineOffset: lineStart, to: out, palette: palette)
                lineStart = lineEnd
                continue
            }

            if isMarkdown {
                applyMarkdownSourceLine(lineStr, lineOffset: lineStart, to: out, palette: palette)
                lineStart = lineEnd
                continue
            }

            if isTOML {
                let trimmed = lineStr.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                    out.addAttribute(.foregroundColor, value: palette.type, range: lineRange)
                    lineStart = lineEnd
                    continue
                }
            }

            tokenizeLine(
                lineStr,
                lineOffset: lineStart,
                ext: ext,
                keywords: keywords,
                allowHashComments: allowHashComments,
                allowBlockComments: allowBlockComments,
                isHTML: isHTML,
                isJSON: isJSON,
                isYAML: isYAML,
                isTOML: isTOML,
                inBlockComment: &inBlockComment,
                inHTMLComment: &inHTMLComment,
                inTripleQuote: &inTripleQuote,
                to: out,
                palette: palette
            )

            lineStart = lineEnd
        }

        return out
    }

    // MARK: - Line Tokenizers

    private static func applyDiffLine(
        _ line: String,
        lineOffset: Int,
        to out: NSMutableAttributedString,
        palette: Palette
    ) {
        let len = (line as NSString).length
        guard len > 0 else { return }
        let range = NSRange(location: lineOffset, length: len)
        if line.hasPrefix("@@") {
            out.addAttribute(.foregroundColor, value: palette.diffHunk, range: range)
        } else if line.hasPrefix("+") && !line.hasPrefix("+++") {
            out.addAttribute(.foregroundColor, value: palette.diffAdded, range: range)
        } else if line.hasPrefix("-") && !line.hasPrefix("---") {
            out.addAttribute(.foregroundColor, value: palette.diffRemoved, range: range)
        } else if line.hasPrefix("diff ") || line.hasPrefix("index ") || line.hasPrefix("---") || line.hasPrefix("+++") {
            out.addAttribute(.foregroundColor, value: palette.comment, range: range)
        }
    }

    private static func applyMarkdownSourceLine(
        _ line: String,
        lineOffset: Int,
        to out: NSMutableAttributedString,
        palette: Palette
    ) {
        let len = (line as NSString).length
        guard len > 0 else { return }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let range = NSRange(location: lineOffset, length: len)
        if trimmed.hasPrefix("#") {
            out.addAttribute(.foregroundColor, value: palette.heading, range: range)
            return
        }
        if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
            out.addAttribute(.foregroundColor, value: palette.attribute, range: range)
            return
        }
        if trimmed.hasPrefix(">") {
            out.addAttribute(.foregroundColor, value: palette.comment, range: range)
            return
        }
        if trimmed.hasPrefix("|") && trimmed.hasSuffix("|") {
            out.addAttribute(.foregroundColor, value: palette.type, range: range)
        } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
            if let markerIdx = line.firstIndex(where: { $0 == "-" || $0 == "*" || $0 == "+" }) {
                let u16Pos = line[..<markerIdx].utf16.count
                out.addAttribute(.foregroundColor, value: palette.keyword, range: NSRange(location: lineOffset + u16Pos, length: 1))
            }
        }

        // Highlight inline `code`, **bold**, and [link](url) spans
        let units = Array(line.utf16)
        let n = units.count
        var i = 0
        while i < n {
            if units[i] == 0x60 /* ` */ {
                var j = i + 1
                while j < n && units[j] != 0x60 { j += 1 }
                if j < n {
                    out.addAttribute(.foregroundColor, value: palette.string, range: NSRange(location: lineOffset + i, length: j - i + 1))
                    i = j + 1
                    continue
                }
            } else if units[i] == 0x2A /* * */ && i + 1 < n && units[i + 1] == 0x2A {
                var j = i + 2
                while j + 1 < n && !(units[j] == 0x2A && units[j + 1] == 0x2A) { j += 1 }
                if j + 1 < n {
                    out.addAttribute(.foregroundColor, value: palette.attribute, range: NSRange(location: lineOffset + i, length: j - i + 2))
                    i = j + 2
                    continue
                }
            } else if units[i] == 0x5B /* [ */ {
                var j = i + 1
                while j < n && units[j] != 0x5D /* ] */ { j += 1 }
                if j + 1 < n && units[j + 1] == 0x28 /* ( */ {
                    var k = j + 2
                    while k < n && units[k] != 0x29 /* ) */ { k += 1 }
                    if k < n {
                        out.addAttribute(.foregroundColor, value: palette.property, range: NSRange(location: lineOffset + i, length: j - i + 1))
                        out.addAttribute(.foregroundColor, value: palette.comment, range: NSRange(location: lineOffset + j + 1, length: k - j))
                        i = k + 1
                        continue
                    }
                }
            }
            i += 1
        }
    }

    private static func tokenizeLine(
        _ line: String,
        lineOffset: Int,
        ext: String,
        keywords: Set<String>,
        allowHashComments: Bool,
        allowBlockComments: Bool,
        isHTML: Bool,
        isJSON: Bool,
        isYAML: Bool,
        isTOML: Bool,
        inBlockComment: inout Bool,
        inHTMLComment: inout Bool,
        inTripleQuote: inout Character?,
        to out: NSMutableAttributedString,
        palette: Palette
    ) {
        let units = Array(line.utf16)
        let n = units.count
        var i = 0

        @inline(__always)
        func paint(_ start: Int, _ end: Int, _ color: PlatformColor) {
            if end > start {
                out.addAttribute(.foregroundColor, value: color, range: NSRange(location: lineOffset + start, length: end - start))
            }
        }

        while i < n {
            // Continue multi-line /* ... */ comment
            if inBlockComment {
                let start = i
                while i < n {
                    if units[i] == 0x2A /* * */ && i + 1 < n && units[i + 1] == 0x2F /* / */ {
                        i += 2
                        inBlockComment = false
                        break
                    }
                    i += 1
                }
                paint(start, i, palette.comment)
                continue
            }

            // Continue multi-line <!-- ... --> comment
            if inHTMLComment {
                let start = i
                while i < n {
                    if units[i] == 0x2D && i + 2 < n && units[i + 1] == 0x2D && units[i + 2] == 0x3E /* --> */ {
                        i += 3
                        inHTMLComment = false
                        break
                    }
                    i += 1
                }
                paint(start, i, palette.comment)
                continue
            }

            // Continue multi-line triple-quoted string (""" or ''')
            if let q = inTripleQuote {
                let qUnit = q.utf16.first!
                let start = i
                while i < n {
                    if units[i] == 0x5C /* \ */ && i + 1 < n {
                        i += 2
                        continue
                    }
                    if units[i] == qUnit && i + 2 < n && units[i + 1] == qUnit && units[i + 2] == qUnit {
                        i += 3
                        inTripleQuote = nil
                        break
                    }
                    i += 1
                }
                paint(start, i, palette.string)
                continue
            }

            let u = units[i]

            // Start HTML/XML comment <!--
            if isHTML && u == 0x3C /* < */ && i + 3 < n && units[i + 1] == 0x21 && units[i + 2] == 0x2D && units[i + 3] == 0x2D {
                let start = i
                i += 4
                inHTMLComment = true
                while i < n {
                    if units[i] == 0x2D && i + 2 < n && units[i + 1] == 0x2D && units[i + 2] == 0x3E {
                        i += 3
                        inHTMLComment = false
                        break
                    }
                    i += 1
                }
                paint(start, i, palette.comment)
                continue
            }

            // HTML/XML tag name `<tag` or `</tag`
            if isHTML && u == 0x3C /* < */ {
                var j = i + 1
                if j < n && units[j] == 0x2F { j += 1 }
                let nameStart = j
                while j < n && (isIdentContinue(units[j]) || units[j] == 0x2D || units[j] == 0x3A) {
                    j += 1
                }
                if j > nameStart {
                    paint(nameStart, j, palette.keyword)
                    i = j
                    continue
                }
            }

            // Block comment /* ... */
            if allowBlockComments && u == 0x2F /* / */ && i + 1 < n && units[i + 1] == 0x2A /* * */ {
                let start = i
                i += 2
                inBlockComment = true
                while i < n {
                    if units[i] == 0x2A && i + 1 < n && units[i + 1] == 0x2F {
                        i += 2
                        inBlockComment = false
                        break
                    }
                    i += 1
                }
                paint(start, i, palette.comment)
                continue
            }

            // Line comments: //, -- (SQL/Lua), # (Python/Shell/YAML/TOML)
            if (u == 0x2F && i + 1 < n && units[i + 1] == 0x2F)
                || ((ext == "sql" || ext == "lua") && u == 0x2D && i + 1 < n && units[i + 1] == 0x2D)
                || (u == 0x23 && allowHashComments) {
                paint(i, n, palette.comment)
                break
            }

            // Rust attribute `#[...]` or `#![...]`
            if ext == "rs" && u == 0x23 && i + 1 < n && (units[i + 1] == 0x5B || (units[i + 1] == 0x21 && i + 2 < n && units[i + 2] == 0x5B)) {
                var j = i + 1
                var depth = 0
                while j < n {
                    if units[j] == 0x5B { depth += 1 }
                    else if units[j] == 0x5D {
                        depth -= 1
                        if depth <= 0 { j += 1; break }
                    }
                    j += 1
                }
                paint(i, j, palette.attribute)
                i = j
                continue
            }

            // C/C++ preprocessor `#include`, `#define`, etc.
            if u == 0x23 && ["c", "h", "cc", "cpp", "cxx", "hpp", "m", "mm", "metal"].contains(ext) {
                let prefixSpace = units[..<i].allSatisfy { $0 == 0x20 || $0 == 0x09 }
                if prefixSpace {
                    var j = i + 1
                    while j < n && isIdentContinue(units[j]) { j += 1 }
                    paint(i, j, palette.keyword)
                    i = j
                    continue
                }
            }

            // Swift / Python / Java / TS decorators `@MainActor`, `@Observable`, `@staticmethod`
            if u == 0x40 /* @ */ && i + 1 < n && isIdentStart(units[i + 1]) {
                var j = i + 2
                while j < n && isIdentContinue(units[j]) { j += 1 }
                paint(i, j, palette.attribute)
                i = j
                continue
            }

            // Triple-quoted strings (`"""` / `'''`)
            if (u == 0x22 || u == 0x27) && i + 2 < n && units[i + 1] == u && units[i + 2] == u && (ext == "py" || ext == "swift" || ext == "kt" || ext == "toml") {
                let start = i
                i += 3
                inTripleQuote = (u == 0x22) ? "\"" : "'"
                while i < n {
                    if units[i] == 0x5C && i + 1 < n { i += 2; continue }
                    if units[i] == u && i + 2 < n && units[i + 1] == u && units[i + 2] == u {
                        i += 3
                        inTripleQuote = nil
                        break
                    }
                    i += 1
                }
                paint(start, i, palette.string)
                continue
            }

            // Strings ("...", '...', `...`)
            if u == 0x22 || (u == 0x27 && ext != "rs") || (u == 0x60 && ["js", "jsx", "ts", "tsx", "mjs", "cjs", "go", "sh", "bash", "zsh"].contains(ext)) {
                let quote = u
                var j = i + 1
                while j < n {
                    if units[j] == 0x5C && j + 1 < n {
                        j += 2
                        continue
                    }
                    if units[j] == quote {
                        j += 1
                        break
                    }
                    j += 1
                }
                if isJSON {
                    var k = j
                    while k < n && (units[k] == 0x20 || units[k] == 0x09) { k += 1 }
                    paint(i, j, (k < n && units[k] == 0x3A) ? palette.property : palette.string)
                } else {
                    paint(i, j, palette.string)
                }
                i = j
                continue
            }

            // Numbers
            if isDigit(u) && (i == 0 || !isIdentContinue(units[i - 1])) {
                var j = i + 1
                while j < n && (isHexOrNumChar(units[j])) {
                    j += 1
                }
                paint(i, j, palette.number)
                i = j
                continue
            }

            // Identifiers, keywords, types, YAML/TOML keys
            if isIdentStart(u) {
                var j = i + 1
                while j < n && (isIdentContinue(units[j]) || ((isYAML || isTOML || ext == "css" || ext == "scss") && units[j] == 0x2D)) {
                    j += 1
                }
                let word = String(decoding: units[i..<j], as: UTF16.self)
                if keywords.contains(word) {
                    paint(i, j, palette.keyword)
                } else if isYAML && j < n && units[j] == 0x3A {
                    paint(i, j, palette.property)
                } else if isTOML && units[..<i].allSatisfy({ $0 == 0x20 || $0 == 0x09 }) {
                    var k = j
                    while k < n && (units[k] == 0x20 || units[k] == 0x09) { k += 1 }
                    if k < n && units[k] == 0x3D {
                        paint(i, j, palette.property)
                    }
                } else if isHTML && j < n && units[j] == 0x3D {
                    paint(i, j, palette.property)
                } else if (ext == "css" || ext == "scss") && j < n && units[j] == 0x3A {
                    paint(i, j, palette.property)
                } else if units[i] >= 0x41 && units[i] <= 0x5A && (j - i) > 1 {
                    paint(i, j, palette.type)
                }
                i = j
                continue
            }

            i += 1
        }
    }

    // MARK: - Helpers

    private static func normalizeLanguage(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "rust": return "rs"
        case "python", "python3": return "py"
        case "typescript": return "ts"
        case "javascript": return "js"
        case "shell", "shellscript", "console": return "sh"
        case "golang": return "go"
        case "c++": return "cpp"
        case "objc", "objective-c", "objectivec": return "m"
        case "kotlin": return "kt"
        case "ruby": return "rb"
        case "markdown": return "md"
        case "docker": return "dockerfile"
        default: return lower
        }
    }

    /// Resolves the code preview monospace font with OpenType contextual alternates (`calt`) and
    /// ligatures (`liga`) disabled. Fonts like JetBrains Mono ship extensive `calt` GSUB rules that
    /// trigger O(N²) `TRunGlue::SelectRunForIndex` shaping hangs in CoreText when combined with many
    /// syntax-highlight color runs on long lines, and also slow normal multi-line layout by ~3.5x.
    public static func resolvePreviewFont(size: CGFloat, name: String?) -> PlatformFont {
        let base: PlatformFont
        if let name, !name.isEmpty, let custom = PlatformFont(name: name, size: size) {
            base = custom
        } else {
            base = PlatformFont.monospacedSystemFont(ofSize: size, weight: .regular)
        }
        #if canImport(AppKit)
        let desc = base.fontDescriptor.addingAttributes([
            .featureSettings: [
                [
                    NSFontDescriptor.FeatureKey.typeIdentifier: kContextualAlternatesType,
                    NSFontDescriptor.FeatureKey.selectorIdentifier: kContextualAlternatesOffSelector,
                ],
                [
                    NSFontDescriptor.FeatureKey.typeIdentifier: kLigaturesType,
                    NSFontDescriptor.FeatureKey.selectorIdentifier: kCommonLigaturesOffSelector,
                ],
                [
                    NSFontDescriptor.FeatureKey.typeIdentifier: kLigaturesType,
                    NSFontDescriptor.FeatureKey.selectorIdentifier: kRareLigaturesOffSelector,
                ],
            ]
        ])
        return NSFont(descriptor: desc, size: size) ?? base
        #elseif canImport(UIKit)
        let desc = base.fontDescriptor.addingAttributes([
            .featureSettings: [
                [
                    UIFontDescriptor.FeatureKey.type: kContextualAlternatesType,
                    UIFontDescriptor.FeatureKey.selector: kContextualAlternatesOffSelector,
                ],
                [
                    UIFontDescriptor.FeatureKey.type: kLigaturesType,
                    UIFontDescriptor.FeatureKey.selector: kCommonLigaturesOffSelector,
                ],
                [
                    UIFontDescriptor.FeatureKey.type: kLigaturesType,
                    UIFontDescriptor.FeatureKey.selector: kRareLigaturesOffSelector,
                ],
            ]
        ])
        return UIFont(descriptor: desc, size: size)
        #else
        return base
        #endif
    }

    @inline(__always) private static func isDigit(_ u: UInt16) -> Bool { u >= 0x30 && u <= 0x39 }
    @inline(__always) private static func isIdentStart(_ u: UInt16) -> Bool {
        (u >= 0x41 && u <= 0x5A) || (u >= 0x61 && u <= 0x7A) || u == 0x5F
    }
    @inline(__always) private static func isIdentContinue(_ u: UInt16) -> Bool {
        isIdentStart(u) || isDigit(u)
    }
    @inline(__always) private static func isHexOrNumChar(_ u: UInt16) -> Bool {
        isDigit(u) || (u >= 0x41 && u <= 0x46) || (u >= 0x61 && u <= 0x66)
            || u == 0x2E || u == 0x5F || u == 0x78 || u == 0x58 || u == 0x62 || u == 0x6F
    }
}
