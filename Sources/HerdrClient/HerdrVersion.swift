import Foundation
import TerminalBackend

/// A herdr version number: see `BackendVersion`.
public typealias HerdrVersion = BackendVersion

extension BackendVersion {
    /// The oldest herdr server this client was tested against.
    public static let minimumSupported = BackendVersion(major: 0, minor: 9, patch: 0)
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

    /// Whether `ping` advertises the endpoint protocol (`endpoint_protocol_generation`, from 0.9.0) that terminals can use.
    public var hasEndpoint: Bool { capabilities.contains("endpoint_protocol_generation") }

    /// What the app shows and decides with, from what herdr said.
    public var backendInfo: BackendInfo {
        BackendInfo(
            kind: .herdr, versionText: versionText, protocolVersion: protocolVersion, capabilities: capabilities,
            supportsTerminalMouse: supportsTerminalMouse, terminalMouseMinimum: Self.terminalMouseMinimum
        )
    }
}
