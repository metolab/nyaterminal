import Foundation

/// Why a private key cannot be imported. libssh2 reports all of these as one error, so `Vault`
/// checks them itself and the user can be told what to do.
public enum KeyImportError: Error, Hashable, Sendable {
    /// The key is encrypted and no passphrase was given.
    case passphraseRequired
    /// The passphrase does not decrypt this key.
    case wrongPassphrase
    /// A key in another format, such as PEM or PuTTY. Convert it with `ssh-keygen -p`.
    case unsupportedFormat(String)
    /// Not one of ed25519, ecdsa, rsa. Security keys cannot work here.
    case unsupportedKeyType(String)
    /// Encrypted with a cipher or key derivation this app does not implement.
    case unsupportedEncryption(String)
    /// Not a valid key: truncated, damaged, or its private and public parts do not match.
    case malformedKey(String)
}
