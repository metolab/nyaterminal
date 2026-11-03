import Foundation

/// A herdr version number. Anything after the third number, such as a preview suffix, is ignored.
public struct HerdrVersion: Hashable, Sendable, Comparable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    /// Reads `0.9.0`, `herdr 0.9.0` or `0.9.0-preview.1`.
    public init?(_ text: String) {
        let word = text.split(whereSeparator: \.isWhitespace).last.map(String.init) ?? text
        let core = word.drop { !$0.isNumber }.prefix { $0.isNumber || $0 == "." }
        let parts = core.split(separator: ".").compactMap { Int($0) }
        guard parts.count >= 2 else { return nil }
        self.init(major: parts[0], minor: parts[1], patch: parts.count > 2 ? parts[2] : 0)
    }

    public var description: String { "\(major).\(minor).\(patch)" }

    public static func < (lhs: HerdrVersion, rhs: HerdrVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    /// The oldest server this client was tested against.
    public static let minimumSupported = HerdrVersion(major: 0, minor: 9, patch: 0)
}

/// What `ping` says about a server, and what follows from it.
public struct HerdrServerInfo: Hashable, Sendable {
    public let versionText: String
    public let version: HerdrVersion?
    public let protocolVersion: Int
    /// `capabilities` flags that were `true`. Terminal commands are not advertised here.
    public let capabilities: Set<String>

    public init(versionText: String, protocolVersion: Int, capabilities: Set<String> = []) {
        self.versionText = versionText
        self.version = HerdrVersion(versionText)
        self.protocolVersion = protocolVersion
        self.capabilities = capabilities
    }

    /// False for a server older than the minimum, or one whose version cannot be read.
    public var isSupported: Bool {
        guard let version else { return false }
        return version >= HerdrVersion.minimumSupported
    }

    /// `terminal.mouse` exists from 0.9.2, which is where the source first has it. 0.9.0 and 0.9.1 ignore it.
    public var supportsTerminalMouse: Bool {
        guard let version else { return false }
        return version >= Self.terminalMouseMinimum
    }

    public static let terminalMouseMinimum = HerdrVersion(major: 0, minor: 9, patch: 2)
}
