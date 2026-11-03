import Foundation

/// A path on a machine, as the bytes the machine uses.
///
/// POSIX names are bytes, and a server can hold names that are not UTF-8. `value` is for showing and for the many paths that are
/// text anyway. It is lossy for such a name, with U+FFFD standing for what cannot be read, so anything that goes back to the
/// machine passes the path itself and never rebuilds it from `value`. Not expanded on the client.
public struct RemotePath: Hashable, Sendable, Codable, CustomStringConvertible {
    public let bytes: [UInt8]

    public init(_ value: String) {
        bytes = Array(value.utf8)
    }

    public init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    /// What to show. Exact only if `isValidText`.
    public var value: String { Self.text(of: bytes) }

    public var description: String { value }

    /// Whether `value` says exactly what the machine holds.
    public var isValidText: Bool { String(bytes: bytes, encoding: .utf8) != nil }

    /// Tells two paths apart even if they read the same on screen: for an identity in a list, not for showing.
    public var identity: String {
        isValidText ? value : value + "\u{0}" + bytes.map { String(format: "%02x", $0) }.joined()
    }

    public var isAbsolute: Bool { bytes.first == Self.slash }

    private static let slash = UInt8(ascii: "/")

    /// The final component. For `/` it is `/`.
    public var lastComponent: String { Self.text(of: Array(lastComponentBytes)) }

    /// What can be shown of some bytes, with U+FFFD for what cannot.
    static func text(of bytes: [UInt8]) -> String {
        if let text = String(bytes: bytes, encoding: .utf8) { return text }
        var scalars = String.UnicodeScalarView()
        var decoder = UTF8()
        var iterator = bytes.makeIterator()
        while true {
            switch decoder.decode(&iterator) {
            case .scalarValue(let scalar): scalars.append(scalar)
            case .error: scalars.append("\u{FFFD}")
            case .emptyInput: return String(scalars)
            }
        }
    }

    private var lastComponentBytes: ArraySlice<UInt8> {
        let trimmed = bytes.count > 1 && bytes.last == Self.slash ? bytes.dropLast() : bytes[...]
        guard trimmed != [Self.slash], let slash = trimmed.lastIndex(of: Self.slash) else { return trimmed }
        return trimmed[trimmed.index(after: slash)...]
    }

    /// Each component, in order. `/` has none.
    public var components: [RemotePath] {
        bytes.split(separator: Self.slash, omittingEmptySubsequences: true).map { RemotePath(bytes: Array($0)) }
    }

    /// The directory holding this path. `/` is its own parent, and a bare name has `.`.
    public var parent: RemotePath {
        let trimmed = bytes.count > 1 && bytes.last == Self.slash ? bytes.dropLast() : bytes[...]
        guard trimmed != [Self.slash] else { return self }
        guard let slash = trimmed.lastIndex(of: Self.slash) else { return RemotePath(".") }
        return slash == trimmed.startIndex ? RemotePath("/") : RemotePath(bytes: Array(trimmed[..<slash]))
    }

    public func appending(_ component: String) -> RemotePath {
        appending(bytes: Array(component.utf8))
    }

    /// A name from a listing, exactly as the machine has it.
    public func appending(_ entry: RemoteDirectoryEntry) -> RemotePath {
        appending(bytes: entry.rawName)
    }

    private func appending(bytes component: [UInt8]) -> RemotePath {
        if bytes.isEmpty { return RemotePath(bytes: component) }
        return RemotePath(bytes: bytes.last == Self.slash ? bytes + component : bytes + [Self.slash] + component)
    }

    /// The same path with something added to the end of its last component.
    public func addingSuffix(_ suffix: String) -> RemotePath {
        RemotePath(bytes: bytes + Array(suffix.utf8))
    }

    /// Makes `~`, `~/x` and relative paths absolute against `home`. Other `~user` forms are left
    /// as they are, since only the remote side can expand them.
    public func resolved(home: RemotePath) -> RemotePath {
        let tilde = UInt8(ascii: "~")
        if bytes == [tilde] { return home }
        if bytes.starts(with: [tilde, Self.slash]) {
            return home.appending(bytes: Array(bytes.dropFirst(2)))
        }
        if isAbsolute || bytes.first == tilde { return self }
        return home.appending(bytes: bytes)
    }

    private enum CodingKeys: String, CodingKey {
        case value, bytes
    }

    /// Text, as it always was in stored routes. `bytes` appears only for a name that is not text.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let raw = try container.decodeIfPresent(Data.self, forKey: .bytes) {
            bytes = Array(raw)
        } else {
            bytes = Array(try container.decode(String.self, forKey: .value).utf8)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(value, forKey: .value)
        if !isValidText { try container.encode(Data(bytes), forKey: .bytes) }
    }
}

/// A command line for an exec channel. sshd hands it to the account's login shell, which may be `sh`, `bash`, `zsh`, `fish`, `csh` or
/// `tcsh`, and those disagree about almost everything. So the product's command lines are only ever words, each quoted the way all of
/// them read alike (`quoted`), and anything with logic in it is a one-line `sh -c` script with its values as separate words
/// (`script`). Nothing else is left for the login shell to parse. See "Remote commands" in docs/ARCHITECTURE.md.
public struct RemoteCommand: Hashable, Sendable, CustomStringConvertible {
    public let commandLine: String

    /// A line as it is, for the login shell to parse however it does. For tests and fixtures, whose commands are known to the shell
    /// they run on. `scripts/check-boundaries.pl` refuses it in the product.
    public init(loginShellLine commandLine: String) {
        self.commandLine = commandLine
    }

    /// One word each. A word that no quoting reads alike in every shell, which is one with `!` (history in `csh`, even quoted and
    /// with `-c`) or a line break (which `csh` refuses inside quotes), sends the whole vector through `decoder` as octal digits.
    public init(arguments: [String]) {
        if arguments.allSatisfy(Self.isQuotableEverywhere) {
            commandLine = arguments.map(Self.quoted).joined(separator: " ")
        } else {
            let encoded = arguments.map { Self.octal($0) }
            commandLine = (["sh", "-c", Self.decoder, "sh"] + encoded).map(Self.quoted).joined(separator: " ")
        }
    }

    /// `sh -c SCRIPT NAME ARGUMENTS...`: the script sees `NAME` as `$0` and the rest as `$1` on. The script is one line, since
    /// `csh` refuses a line break inside quotes.
    public static func script(_ script: String, name: String, arguments: [String] = []) -> RemoteCommand {
        RemoteCommand(arguments: ["sh", "-c", script, name] + arguments)
    }

    public var description: String { commandLine }

    /// `value` as one word in `sh`, `bash`, `zsh`, `fish`, `csh` and `tcsh` alike: single quotes around everything but `'` and `\`,
    /// which go outside them as `\'` and `\\`. Inside single quotes `fish` reads `\'` and `\\` as escapes and the others do not, and
    /// outside them all six read both the same. Not for `!` or a line break, see `init(arguments:)`.
    public static func quoted(_ value: String) -> String {
        var word = "'"
        for character in value.unicodeScalars {
            switch character {
            case "'": word += #"'\''"#
            case "\\": word += #"'\\'"#
            default: word.unicodeScalars.append(character)
            }
        }
        return word + "'"
    }

    static func isQuotableEverywhere(_ value: String) -> Bool {
        !value.unicodeScalars.contains { $0 == "!" || $0 == "\n" || $0 == "\r" }
    }

    /// Each byte as three octal digits, which every shell passes on as they are.
    static func octal(_ value: String) -> String {
        value.utf8.map { byte in
            let digits = String(byte, radix: 8)
            return String(repeating: "0", count: 3 - digits.count) + digits
        }.joined()
    }

    /// Turns each octal word back into its bytes and runs the result. `printf` takes `\ooo` in its format in every POSIX shell,
    /// and every byte is one, so nothing in a value can be a format directive. The `x` keeps a line break at the end, which `$(...)`
    /// would drop.
    static let decoder = #"n=$#; for a do v=$(printf "$(printf %s "$a" | sed "s/.../\\\\&/g")x"); "#
        + #"set -- "$@" "${v%x}"; done; shift $n; exec "$@""#
}
