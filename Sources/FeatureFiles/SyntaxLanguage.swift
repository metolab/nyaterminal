import Foundation

/// What the highlighter knows of a language: its comments, quotes and keywords, chosen by the file's name.
struct SyntaxLanguage: Sendable {
    enum Family: Sendable { case cLike, hash, sql, lua, markup, markdown, lisp, plain }

    struct Block: Sendable {
        let open: String
        let close: String
    }

    var family = Family.plain
    var lineComments: [String] = []
    var blockComment: Block?
    var quotes: Set<Unicode.Scalar> = ["\"", "'"]
    var longStrings: [String] = []
    var keywords: Set<String> = []
    var typesAreCapitalised = false

    init(fileName: String) {
        let lower = fileName.lowercased()
        let ext = (lower as NSString).pathExtension
        let base = (lower as NSString).lastPathComponent
        if let made = Self.byExtension.first(where: { $0.extensions.contains(ext) }) {
            self = made.language(ext)
        } else if Self.scriptNames.contains(base) {
            self = .hash(Keywords.shell.union(Keywords.config).union(Keywords.ruby))
        } else {
            self = .plain
        }
    }

    private init() {}

    /// `don't` in prose and `'a` in Rust are not strings.
    func apostropheIsWord(_ scalars: [Unicode.Scalar], _ index: Int) -> Bool {
        guard family != .hash, family != .sql, family != .lua, index > 0 else { return false }
        return SyntaxHighlighter.isWordScalar(scalars[index - 1])
    }

    // MARK: Kinds of language

    private static let plain = SyntaxLanguage()

    private static func cLike(_ words: Set<String>, types: Bool = true, long: [String] = []) -> SyntaxLanguage {
        var language = SyntaxLanguage()
        language.family = .cLike
        language.lineComments = ["//"]
        language.blockComment = Block(open: "/*", close: "*/")
        language.keywords = words
        language.typesAreCapitalised = types
        language.longStrings = long
        return language
    }

    private static func hash(_ words: Set<String>, comments: [String] = ["#"]) -> SyntaxLanguage {
        var language = SyntaxLanguage()
        language.family = .hash
        language.lineComments = comments
        language.keywords = words
        return language
    }

    private static func with(_ language: SyntaxLanguage, _ change: (inout SyntaxLanguage) -> Void) -> SyntaxLanguage {
        var language = language
        change(&language)
        return language
    }

    private struct Entry: Sendable {
        let extensions: Set<String>
        let language: @Sendable (String) -> SyntaxLanguage
    }

    /// Files known by their whole name, all of them scripts or their kin.
    private static let scriptNames: Set<String> = [
        "makefile", "gnumakefile", "dockerfile", "containerfile", "gemfile", "rakefile", "podfile", "brewfile",
        "procfile",
        "vagrantfile", ".bashrc", ".zshrc", ".profile", ".bash_profile", ".zprofile", ".env"
    ]

    private static let byExtension: [Entry] = [
        Entry(extensions: ["swift"]) { _ in cLike(Keywords.swift, long: ["\"\"\""]) },
        Entry(extensions: ["c", "h", "cc", "cpp", "cxx", "hpp", "hh", "m", "mm", "ino", "cu", "metal"]) { _ in
            cLike(Keywords.cFamily)
        },
        Entry(extensions: ["java", "kt", "kts", "scala", "groovy", "gradle", "cs", "dart"]) { _ in
            cLike(Keywords.jvm, long: ["\"\"\""])
        },
        Entry(extensions: ["js", "jsx", "ts", "tsx", "mjs", "cjs", "vue", "svelte"]) { _ in
            with(cLike(Keywords.javascript)) { $0.quotes.insert("`") }
        },
        Entry(extensions: ["go"]) { _ in cLike(Keywords.golang, long: ["`"]) },
        Entry(extensions: ["rs"]) { _ in cLike(Keywords.rust) },
        Entry(extensions: ["zig", "proto", "php", "sol"]) { _ in cLike(Keywords.common) },
        Entry(extensions: ["css", "scss", "less"]) { ext in
            with(cLike(Keywords.css, types: false)) { $0.lineComments = ext == "css" ? [] : ["//"] }
        },
        Entry(extensions: ["json", "jsonc", "json5"]) { _ in cLike(["true", "false", "null"], types: false) },
        Entry(extensions: ["py", "pyi", "pyw"]) { _ in
            with(hash(Keywords.python)) {
                $0.longStrings = ["\"\"\"", "'''"]
                $0.typesAreCapitalised = true
            }
        },
        Entry(extensions: ["rb", "rake", "gemspec"]) { _ in
            with(hash(Keywords.ruby)) { $0.typesAreCapitalised = true }
        },
        Entry(extensions: ["sh", "bash", "zsh", "fish", "ksh", "command", "env", "envrc"]) { _ in
            with(hash(Keywords.shell)) { $0.quotes.insert("`") }
        },
        Entry(extensions: [
            "yaml", "yml", "toml", "conf", "cfg", "properties", "nix", "cmake", "r", "pl", "pm", "tf", "hcl", "ps1",
            "dockerfile", "mk", "gitignore", "gitattributes", "editorconfig", "service"
        ]) { _ in hash(Keywords.config) },
        Entry(extensions: ["ini"]) { _ in hash(Keywords.config, comments: [";", "#"]) },
        Entry(extensions: ["sql"]) { _ in
            with(plain) {
                $0.family = .sql
                $0.lineComments = ["--"]
                $0.blockComment = Block(open: "/*", close: "*/")
                $0.keywords = Keywords.sql
            }
        },
        Entry(extensions: ["lua"]) { _ in
            with(plain) {
                $0.family = .lua
                $0.lineComments = ["--"]
                $0.blockComment = Block(open: "--[[", close: "]]")
                $0.longStrings = ["[["]
                $0.keywords = Keywords.lua
            }
        },
        Entry(extensions: ["html", "htm", "xml", "svg", "plist", "xib", "storyboard", "xsd", "xsl", "csproj"]) { _ in
            with(plain) {
                $0.family = .markup
                $0.blockComment = Block(open: "<!--", close: "-->")
            }
        },
        Entry(extensions: ["md", "markdown", "mdx"]) { _ in
            with(plain) {
                $0.family = .markdown
                $0.quotes = []
            }
        },
        Entry(extensions: ["el", "lisp", "clj", "cljs", "scm", "rkt"]) { _ in
            with(plain) {
                $0.family = .lisp
                $0.lineComments = [";"]
                $0.keywords = Keywords.lisp
            }
        }
    ]
}
