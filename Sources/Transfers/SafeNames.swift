import Foundation

/// A file name from somewhere that cannot be trusted, such as a server's directory listing. A name can only be one component:
/// a server that says `../../.ssh/config` or `/etc/passwd` is refused, whatever it thinks it is doing.
public enum SafeName {
    /// Can be a single component on POSIX at all. `.` and `..` are components, and mean something else.
    public static func isSingleComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.unicodeScalars.contains("\0")
            && name.utf8.count <= 255
    }

    /// What to call a remote file on this machine. `nil` if it is refused. Control characters are legal in a POSIX name, and
    /// useless in one here: they become `_`, and a collision that makes is an ordinary conflict.
    public static func localName(forRemote name: String) -> String? {
        guard isSingleComponent(name) else { return nil }
        let mapped = name.unicodeScalars.map { isControl($0) ? "_" : String($0) }.joined()
        // Names are compared normalized on APFS, so this is what it would end up as anyway.
        return mapped.precomposedStringWithCanonicalMapping
    }

    /// Something to show a person, whatever a name holds: a name with an escape sequence must not reach a terminal or a label.
    public static func display(_ name: String) -> String {
        String(String.UnicodeScalarView(name.unicodeScalars.map { isControl($0) ? "\u{FFFD}" : $0 }))
    }

    public static func hasControlCharacters(_ name: String) -> Bool {
        name.unicodeScalars.contains(where: isControl)
    }

    private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value < 0x20 || scalar.value == 0x7F || (0x80...0x9F).contains(scalar.value)
            || (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value)
    }

    /// `report.txt` becomes `report (2).txt`. Dotfiles keep their dot: `.env (2)`.
    public static func numbered(_ name: String, _ number: Int) -> String {
        let url = name as NSString
        let stem = url.deletingPathExtension
        let ext = url.pathExtension
        return ext.isEmpty || stem.isEmpty ? "\(name) (\(number))" : "\(stem) (\(number)).\(ext)"
    }

    /// The name of a temporary file. Short and made here, so a long or strange target name cannot make it fail. It is hidden,
    /// and the browser hides it.
    static func temporaryName() -> String {
        prefix + UUID().uuidString.prefix(12).lowercased()
    }

    /// What a file in flight is called while it is not yet the target.
    public static let prefix = ".nyapart-"

    /// Exactly what `temporaryName` makes, and so something this app wrote.
    public static func isTemporaryName(_ name: String) -> Bool {
        guard name.hasPrefix(prefix) else { return false }
        let tail = name.dropFirst(prefix.count)
        return tail.count == 12 && tail.allSatisfy { $0 == "-" || $0.isHexDigit }
    }
}
