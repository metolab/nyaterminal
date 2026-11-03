import Foundation
import HostLink
import Vault

extension KeyNameIssue {
    var message: String {
        switch self {
        case .required: L10n.text("issue.required")
        case .duplicate: L10n.text("issue.duplicateName")
        case .tooLong: L10n.text("issue.tooLong")
        }
    }
}

extension KeyImportModel.Problem {
    /// A summary, and the technical detail if there is one.
    var text: (summary: String, detail: String?) {
        switch self {
        case .emptyKey: (L10n.text("import.problem.empty"), nil)
        case .fileTooLarge: (L10n.text("import.problem.tooLarge"), nil)
        case .fileUnreadable(let detail): (L10n.text("import.problem.unreadable"), detail)
        case .storeFailed(let detail): (L10n.text("import.problem.store"), detail)
        case .rejected(let error): Self.describe(error)
        }
    }

    private static func describe(_ error: KeyImportError) -> (String, String?) {
        switch error {
        case .passphraseRequired: (L10n.text("import.problem.passphraseRequired"), nil)
        case .wrongPassphrase: (L10n.text("import.problem.wrongPassphrase"), nil)
        case .unsupportedFormat(let detail): (L10n.text("import.problem.format"), detail)
        case .unsupportedKeyType(let detail): (L10n.text("import.problem.keyType"), detail)
        case .unsupportedEncryption(let detail): (L10n.text("import.problem.encryption"), detail)
        case .malformedKey(let detail): (L10n.text("import.problem.malformed"), detail)
        }
    }
}

extension HostLinkError {
    /// What an installation failure means, and the transport's own words.
    var installText: (summary: String, detail: String?) {
        switch self {
        case .authenticationFailed(let detail): (L10n.text("install.failure.auth"), detail)
        case .hostKeyUnknown: (L10n.text("install.failure.hostKeyUnknown"), nil)
        case .hostKeyChanged: (L10n.text("install.failure.hostKeyChanged"), nil)
        case .networkUnreachable(let detail): (L10n.text("install.failure.network"), detail)
        case .timedOut(let detail): (L10n.text("install.failure.network"), detail)
        case .proxyFailure(let detail): (L10n.text("install.failure.proxy"), detail)
        case .configuration(let detail): (L10n.text("install.failure.configuration"), detail)
        case .protocolFailure(let detail): (L10n.text("install.failure.other"), detail)
        case .channelRefused(let detail), .disconnected(let detail):
            (L10n.text("install.failure.other"), detail)
        case .cancelled, .closed, .fileSystem: (L10n.text("install.failure.other"), nil)
        }
    }
}

extension KeyMetadata {
    var typeName: String {
        switch type {
        case .ed25519: "Ed25519"
        case .ecdsa: "ECDSA"
        case .rsa: "RSA"
        }
    }
}
