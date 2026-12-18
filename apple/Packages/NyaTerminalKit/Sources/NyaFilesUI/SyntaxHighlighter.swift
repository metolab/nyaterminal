import SwiftUI

/// Lightweight native syntax highlighter for the Files code preview panel.
public enum SyntaxHighlighter {
    private static let shellKeywords: Set<String> = [
        "if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while", "until",
        "case", "esac", "function", "export", "local", "readonly", "return", "exit", "set",
        "unset", "echo", "printf", "source", "true", "false",
    ]

    private static let cLikeKeywords: Set<String> = [
        "if", "else", "switch", "case", "default", "for", "while", "do", "break", "continue",
        "return", "struct", "union", "enum", "typedef", "const", "static", "extern", "volatile",
        "inline", "sizeof", "void", "char", "short", "int", "long", "float", "double", "signed",
        "unsigned", "bool", "true", "false", "NULL", "nullptr", "class", "public", "private",
        "protected", "namespace", "using", "template", "typename", "virtual", "override", "auto",
        "constexpr", "noexcept", "new", "delete", "try", "catch", "throw", "include", "define",
    ]

    private static let jsKeywords: Set<String> = [
        "function", "const", "let", "var", "export", "import", "from", "default", "interface",
        "type", "class", "extends", "implements", "if", "else", "switch", "case", "for", "of",
        "in", "while", "return", "async", "await", "try", "catch", "finally", "throw", "new",
        "true", "false", "null", "undefined", "this", "super", "as", "readonly",
    ]

    private static let languageKeywords: [String: Set<String>] = [
        "rs": ["fn", "let", "mut", "pub", "struct", "enum", "impl", "trait", "for", "in", "if", "else", "match", "while", "loop", "return", "async", "await", "use", "mod", "crate", "self", "Self", "const", "static", "where", "type", "unsafe", "true", "false", "Some", "None", "Ok", "Err", "move", "ref", "as", "break", "continue"],
        "swift": ["func", "let", "var", "public", "private", "internal", "fileprivate", "open", "struct", "class", "enum", "protocol", "extension", "if", "else", "guard", "switch", "case", "default", "for", "in", "while", "repeat", "return", "async", "await", "throws", "try", "catch", "import", "self", "Self", "init", "deinit", "true", "false", "nil", "actor", "some", "any", "final", "static", "override", "weak", "unowned", "defer", "where"],
        "ts": jsKeywords,
        "tsx": jsKeywords,
        "js": jsKeywords,
        "jsx": jsKeywords,
        "mjs": jsKeywords,
        "cjs": jsKeywords,
        "py": ["def", "class", "import", "from", "as", "if", "elif", "else", "for", "in", "while", "return", "yield", "async", "await", "with", "try", "except", "finally", "raise", "pass", "break", "continue", "True", "False", "None", "lambda", "and", "or", "not", "is", "global", "nonlocal"],
        "go": ["func", "package", "import", "type", "struct", "interface", "var", "const", "if", "else", "switch", "case", "default", "for", "range", "return", "go", "defer", "chan", "select", "map", "true", "false", "nil", "break", "continue"],
        "sh": shellKeywords,
        "bash": shellKeywords,
        "zsh": shellKeywords,
        "c": cLikeKeywords,
        "h": cLikeKeywords,
        "cc": cLikeKeywords,
        "cpp": cLikeKeywords,
        "hpp": cLikeKeywords,
        "json": ["true", "false", "null"],
        "jsonc": ["true", "false", "null"],
        "yaml": ["true", "false", "null", "yes", "no"],
        "yml": ["true", "false", "null", "yes", "no"],
        "toml": ["true", "false"],
        "sql": ["SELECT", "FROM", "WHERE", "INSERT", "INTO", "VALUES", "UPDATE", "SET", "DELETE", "CREATE", "TABLE", "INDEX", "PRIMARY", "KEY", "FOREIGN", "JOIN", "LEFT", "RIGHT", "INNER", "ON", "ORDER", "BY", "GROUP", "LIMIT", "AS", "AND", "OR", "NOT", "NULL", "select", "from", "where", "insert", "update", "delete", "create", "table"],
    ]

    private static let hashCommentExts: Set<String> = [
        "py", "sh", "bash", "zsh", "fish", "yml", "yaml", "toml", "ini", "cfg", "conf", "rb", "env",
    ]

    public static func highlight(line: String, fileExtension: String) -> AttributedString {
        let ext = fileExtension.lowercased()
        let keywords = languageKeywords[ext] ?? []
        var result = AttributedString()

        let chars = Array(line)
        var i = 0
        let n = chars.count

        // TOML section headers `[table]`
        if ext == "toml" {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
                var seg = AttributedString(line)
                seg.foregroundColor = Color.teal
                return seg
            }
        }

        while i < n {
            let ch = chars[i]

            // Line comments (//, -- for SQL, or # for shell/py/yaml/toml)
            if (ch == "/" && i + 1 < n && chars[i + 1] == "/")
                || (ext == "sql" && ch == "-" && i + 1 < n && chars[i + 1] == "-")
                || (ch == "#" && hashCommentExts.contains(ext)) {
                var seg = AttributedString(String(chars[i...]))
                seg.foregroundColor = .secondary
                result.append(seg)
                break
            }

            // C/C++ preprocessor directives (`#include`, `#define`, etc.)
            if ch == "#" && ["c", "h", "cc", "cpp", "hpp"].contains(ext) && i == 0 {
                var j = i + 1
                while j < n && (chars[j].isLetter || chars[j] == "_") {
                    j += 1
                }
                var seg = AttributedString(String(chars[i..<j]))
                seg.foregroundColor = Color.purple
                result.append(seg)
                i = j
                continue
            }

            // Strings ("..." or '...')
            if ch == "\"" || (ch == "'" && ext != "rs") {
                let quote = ch
                var j = i + 1
                while j < n {
                    if chars[j] == "\\" && j + 1 < n {
                        j += 2
                        continue
                    }
                    if chars[j] == quote {
                        j += 1
                        break
                    }
                    j += 1
                }
                let rawStr = String(chars[i..<j])
                var seg = AttributedString(rawStr)
                // JSON object keys before `:` stand out cleanly in blue
                if (ext == "json" || ext == "jsonc") {
                    var k = j
                    while k < n && chars[k] == " " { k += 1 }
                    seg.foregroundColor = (k < n && chars[k] == ":") ? Color.blue : Color.orange
                } else {
                    seg.foregroundColor = Color.orange
                }
                result.append(seg)
                i = j
                continue
            }

            // Numbers
            if ch.isNumber && (i == 0 || (!chars[i - 1].isLetter && chars[i - 1] != "_")) {
                var j = i + 1
                while j < n && (chars[j].isHexDigit || chars[j] == "." || chars[j] == "_" || chars[j] == "x" || chars[j] == "X") {
                    j += 1
                }
                var seg = AttributedString(String(chars[i..<j]))
                seg.foregroundColor = Color.cyan
                result.append(seg)
                i = j
                continue
            }

            // Identifiers / Keywords / Types / YAML-TOML keys
            if ch.isLetter || ch == "_" {
                var j = i + 1
                while j < n && (chars[j].isLetter || chars[j].isNumber || chars[j] == "_" || ((ext == "yaml" || ext == "yml" || ext == "toml") && chars[j] == "-")) {
                    j += 1
                }
                let word = String(chars[i..<j])
                var seg = AttributedString(word)
                if keywords.contains(word) {
                    seg.foregroundColor = Color.purple
                } else if (ext == "yaml" || ext == "yml") && j < n && chars[j] == ":" {
                    seg.foregroundColor = Color.blue
                } else if ext == "toml", i == 0 || chars[..<i].allSatisfy({ $0 == " " || $0 == "\t" }) {
                    var k = j
                    while k < n && (chars[k] == " " || chars[k] == "\t") { k += 1 }
                    if k < n && chars[k] == "=" {
                        seg.foregroundColor = Color.blue
                    }
                } else if word.first?.isUppercase == true && word.count > 1 {
                    seg.foregroundColor = Color.teal
                }
                result.append(seg)
                i = j
                continue
            }

            result.append(AttributedString(String(ch)))
            i += 1
        }
        return result
    }
}
