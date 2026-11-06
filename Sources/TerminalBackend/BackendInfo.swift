import Foundation

/// Which kind of persistent terminal keeps a machine's terminals alive. See docs/BACKENDS.md.
public struct BackendKind: RawRepresentable, Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }

    public static let herdr = BackendKind(rawValue: "herdr")
}

/// A version number as a backend states it. Anything after the third number, such as a preview suffix, is ignored.
public struct BackendVersion: Hashable, Sendable, Comparable, CustomStringConvertible {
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

    public static func < (lhs: BackendVersion, rhs: BackendVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}

/// What a running server said about itself when it was reached, and what the app can use of it.
public struct BackendInfo: Hashable, Sendable {
    public let kind: BackendKind
    public let versionText: String
    public let version: BackendVersion?
    public let protocolVersion: Int
    /// The flags the server advertised, as it names them.
    public let capabilities: Set<String>
    /// Whether a click or a drag reaches a program that asked for the mouse.
    public let supportsTerminalMouse: Bool
    /// The first version that passes the mouse on, for saying what to update to. `nil` when there is none to name.
    public let terminalMouseMinimum: BackendVersion?

    public init(
        kind: BackendKind, versionText: String, protocolVersion: Int, capabilities: Set<String> = [],
        supportsTerminalMouse: Bool, terminalMouseMinimum: BackendVersion? = nil
    ) {
        self.kind = kind
        self.versionText = versionText
        self.version = BackendVersion(versionText)
        self.protocolVersion = protocolVersion
        self.capabilities = capabilities
        self.supportsTerminalMouse = supportsTerminalMouse
        self.terminalMouseMinimum = terminalMouseMinimum
    }

    /// Said by a terminal connection rather than the server: what a program copies with OSC 52 reaches this device, as
    /// `TerminalRecord.clipboard`.
    public static let programCopiesCapability = "nya.program_copies"

    public var deliversProgramCopies: Bool { capabilities.contains(Self.programCopiesCapability) }

    /// The same, with `capability` among its capabilities.
    public func adding(capability: String) -> BackendInfo {
        BackendInfo(
            kind: kind, versionText: versionText, protocolVersion: protocolVersion,
            capabilities: capabilities.union([capability]), supportsTerminalMouse: supportsTerminalMouse,
            terminalMouseMinimum: terminalMouseMinimum
        )
    }
}

/// What looking for a backend on a machine found, as far as the app shows it.
public struct BackendLocation: Hashable, Sendable {
    /// The program that starts terminals and servers. `nil` if none was found: a server can still be running, from another install.
    public let binaryPath: String?
    /// What that program says it is, if it was asked while looking.
    public let binaryVersion: String?
    /// Where this session's server listens, as the backend names it: a socket's path, for herdr.
    public let serverAddress: String?

    public init(binaryPath: String?, binaryVersion: String? = nil, serverAddress: String? = nil) {
        self.binaryPath = binaryPath
        self.binaryVersion = binaryVersion
        self.serverAddress = serverAddress
    }
}

/// What updating a backend on a machine did.
public struct BackendUpdateOutcome: Hashable, Sendable {
    /// What the binary says it is now, if it could be asked.
    public let version: String?
    /// What the update said, for showing when it is not what was hoped.
    public let output: String

    public init(version: String?, output: String) {
        self.version = version
        self.output = output
    }
}
