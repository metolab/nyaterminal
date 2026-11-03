/// Keywords by language, enough to colour what a reader looks for. Not complete, and need not be.
enum Keywords {
    static let common: Set<String> = [
        "if", "else", "for", "while", "return", "true", "false", "null", "fn", "const", "var"
    ]

    static let swift: Set<String> = [
        "actor", "any", "as", "associatedtype", "async", "await", "break", "case", "catch", "class", "continue",
        "default", "defer", "deinit", "do", "else", "enum", "extension", "fallthrough", "false", "fileprivate",
        "final", "for", "func", "guard", "if", "import", "in", "init", "inout", "internal", "is", "lazy", "let",
        "mutating", "nil", "nonisolated", "open", "operator", "override", "private", "protocol", "public", "repeat",
        "rethrows", "return", "self", "Self", "some", "static", "struct", "subscript", "super", "switch", "throw",
        "throws", "true", "try", "typealias", "var", "weak", "where", "while", "@MainActor", "@Observable", "@State",
        "@Binding", "@escaping", "@available", "@objc"
    ]

    static let cFamily: Set<String> = [
        "auto", "break", "case", "char", "class", "const", "constexpr", "continue", "default", "delete", "do",
        "double", "else", "enum", "extern", "false", "float", "for", "goto", "if", "inline", "int", "long",
        "namespace", "new", "nullptr", "NULL", "private", "protected", "public", "register", "return", "short",
        "signed", "sizeof", "static", "struct", "switch", "template", "this", "true", "typedef", "typename", "union",
        "unsigned", "using", "virtual", "void", "volatile", "while", "bool", "include", "define", "ifdef", "ifndef",
        "endif", "pragma", "import", "@interface", "@implementation", "@end", "@property", "self", "nil", "YES", "NO"
    ]

    static let jvm: Set<String> = [
        "abstract", "break", "case", "catch", "class", "const", "continue", "data", "default", "do", "else", "enum",
        "extends", "false", "final", "finally", "for", "fun", "if", "implements", "import", "in", "interface", "is",
        "lateinit", "new", "null", "object", "override", "package", "private", "protected", "public", "return",
        "sealed", "static", "super", "suspend", "switch", "this", "throw", "throws", "true", "try", "val", "var",
        "void", "when", "while", "namespace", "using", "async", "await", "def", "lazy", "implicit", "trait", "with",
        "yield"
    ]

    static let javascript: Set<String> = [
        "as", "async", "await", "break", "case", "catch", "class", "const", "continue", "debugger", "default",
        "delete", "do", "else", "enum", "export", "extends", "false", "finally", "for", "from", "function", "if",
        "implements", "import", "in", "instanceof", "interface", "let", "new", "null", "of", "private", "protected",
        "public", "readonly", "return", "static", "super", "switch", "this", "throw", "true", "try", "type", "typeof",
        "undefined", "var", "void", "while", "yield", "keyof", "declare", "namespace", "abstract"
    ]

    static let golang: Set<String> = [
        "break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough", "false", "for",
        "func", "go", "goto", "if", "import", "interface", "iota", "map", "nil", "package", "range", "return",
        "select", "struct", "switch", "true", "type", "var", "string", "int", "int64", "uint", "byte", "rune", "bool",
        "error", "float64", "any"
    ]

    static let rust: Set<String> = [
        "as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum", "extern", "false", "fn",
        "for", "if", "impl", "in", "let", "loop", "match", "mod", "move", "mut", "pub", "ref", "return", "self",
        "Self", "static", "struct", "super", "trait", "true", "type", "unsafe", "use", "where", "while", "u8", "u16",
        "u32", "u64", "usize", "i32", "i64", "f64", "bool", "str", "Some", "None", "Ok", "Err"
    ]

    static let python: Set<String> = [
        "False", "None", "True", "and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del",
        "elif", "else", "except", "finally", "for", "from", "global", "if", "import", "in", "is", "lambda", "nonlocal",
        "not", "or", "pass", "raise", "return", "try", "while", "with", "yield", "self", "match", "case"
    ]

    static let ruby: Set<String> = [
        "alias", "and", "begin", "break", "case", "class", "def", "do", "else", "elsif", "end", "ensure", "false",
        "for", "if", "in", "module", "next", "nil", "not", "or", "redo", "require", "rescue", "retry", "return",
        "self", "super", "then", "true", "undef", "unless", "until", "when", "while", "yield", "attr_reader",
        "attr_accessor", "puts", "source", "gem"
    ]

    static let shell: Set<String> = [
        "if", "then", "else", "elif", "fi", "for", "while", "until", "do", "done", "case", "esac", "in", "function",
        "return", "local", "export", "readonly", "declare", "set", "unset", "shift", "exit", "source", "alias", "echo",
        "printf", "cd", "test", "true", "false", "eval", "exec", "trap", "end", "and", "or", "not", "begin"
    ]

    static let config: Set<String> = [
        "true", "false", "yes", "no", "on", "off", "null", "FROM", "RUN", "CMD", "COPY", "ADD", "ENV", "ARG",
        "WORKDIR", "EXPOSE", "ENTRYPOINT", "USER", "VOLUME", "LABEL", "include", "let", "in", "with", "inherit", "rec",
        "import"
    ]

    static let css: Set<String> = ["important", "media", "import", "keyframes", "from", "to", "root"]

    static let sql: Set<String> = Set([
        "select", "from", "where", "insert", "into", "values", "update", "set", "delete", "create", "table", "drop",
        "alter", "index", "join", "left", "right", "inner", "outer", "on", "and", "or", "not", "null", "is", "in",
        "as", "order", "by", "group", "having", "limit", "offset", "primary", "key", "foreign", "references",
        "default", "distinct", "union", "all", "case", "when", "then", "else", "end", "begin", "commit", "rollback",
        "with", "like"
    ].flatMap { [$0, $0.uppercased()] })

    static let lua: Set<String> = [
        "and", "break", "do", "else", "elseif", "end", "false", "for", "function", "goto", "if", "in", "local", "nil",
        "not", "or", "repeat", "return", "then", "true", "until", "while", "require", "self"
    ]

    static let lisp: Set<String> = [
        "defun", "defmacro", "let", "lambda", "if", "cond", "define", "fn", "defn", "def", "quote", "progn"
    ]
}
