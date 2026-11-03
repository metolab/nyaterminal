import Foundation

public enum SSHKeyType: String, Hashable, Sendable, Codable {
    case ed25519, ecdsa, rsa
}

/// A validated private key, decrypted. Its description never reveals the secret.
public struct OpenSSHPrivateKey: Sendable, CustomStringConvertible {
    public let type: SSHKeyType
    /// The wire name, such as `ecdsa-sha2-nistp256`.
    public let algorithm: String
    /// The public key blob, as in `authorized_keys`.
    public let publicKeyBlob: Data
    public let comment: String
    /// The key in unencrypted OpenSSH format, which is what the Keychain holds and libssh2 reads.
    public let unencryptedPEM: Data

    public var description: String { "OpenSSHPrivateKey(\(algorithm), \(fingerprint))" }

    /// `SHA256:` followed by unpadded base64, the same as `ssh-keygen -l`.
    public var fingerprint: String { Self.fingerprint(ofBlob: publicKeyBlob) }

    /// One `authorized_keys` line, without a line ending.
    public var publicKeyLine: String {
        let base = "\(algorithm) \(publicKeyBlob.base64EncodedString())"
        return comment.isEmpty ? base : "\(base) \(comment)"
    }

    public static func fingerprint(ofBlob blob: Data) -> String {
        let encoded = Secure.sha256(blob).base64EncodedString()
        return "SHA256:" + encoded.replacingOccurrences(of: "=", with: "")
    }

    /// Parses and validates an OpenSSH private key, encrypted or not. This can be slow: decrypting
    /// runs bcrypt on purpose, so do not call it on an actor or thread that must stay responsive.
    public static func parse(_ pem: Data, passphrase: String? = nil) throws(KeyImportError) -> OpenSSHPrivateKey {
        let container = try OpenSSHContainer(pem: pem)
        let plain = try container.decrypted(passphrase: passphrase)
        do {
            var reader = SSHWireReader(plain)
            guard try reader.readUInt32() == reader.readUInt32() else {
                // Without an authentication tag, a wrong key looks like random check integers.
                throw container.isEncrypted ? KeyImportError.wrongPassphrase : .malformedKey("check integers differ")
            }
            let body = try reader.readRemainder()
            return try build(body, publicBlob: container.publicBlob)
        } catch is SSHWireReader.Truncated {
            throw .malformedKey("the private section is truncated")
        } catch let error as KeyImportError {
            throw error
        } catch {
            throw .malformedKey("\(error)")
        }
    }

    private static func build(_ body: Data, publicBlob: Data) throws -> OpenSSHPrivateKey {
        var reader = SSHWireReader(body)
        let algorithm = try reader.readText()
        let type = try KeyMaterial.type(ofAlgorithm: algorithm)
        let bodyPublic = try KeyMaterial.validate(type: type, algorithm: algorithm, reader: &reader)
        guard bodyPublic == publicBlob else {
            throw KeyImportError.malformedKey("the public and private sections are of different keys")
        }
        let comment = try reader.readText()
        let padding = try reader.readRemainder()
        guard padding.enumerated().allSatisfy({ UInt8(truncatingIfNeeded: $0.offset + 1) == $0.element }) else {
            throw KeyImportError.malformedKey("bad padding")
        }
        let trimmed = body.prefix(body.count - padding.count)
        let pem = try OpenSSHContainer.unencryptedPEM(privateBody: trimmed, publicBlob: publicBlob)
        return OpenSSHPrivateKey(
            type: type, algorithm: algorithm, publicKeyBlob: publicBlob, comment: comment, unencryptedPEM: pem
        )
    }
}

/// The outer layers of the format: PEM armor, then the `openssh-key-v1` header.
struct OpenSSHContainer {
    private static let magic = Data("openssh-key-v1\0".utf8)
    private static let beginMarker = "-----BEGIN OPENSSH PRIVATE KEY-----"
    private static let endMarker = "-----END OPENSSH PRIVATE KEY-----"
    private static let maxBcryptRounds: UInt32 = 4096

    let cipherName: String
    let kdfName: String
    let kdfOptions: Data
    let publicBlob: Data
    let encryptedBody: Data
    let trailer: Data

    var isEncrypted: Bool { cipherName != "none" }

    init(pem: Data) throws(KeyImportError) {
        let blob = try Self.dearmored(pem)
        guard blob.starts(with: Self.magic) else { throw .malformedKey("not an openssh-key-v1 blob") }
        do {
            var reader = SSHWireReader(blob.dropFirst(Self.magic.count))
            cipherName = try reader.readText()
            kdfName = try reader.readText()
            kdfOptions = try reader.readString()
            guard try reader.readUInt32() == 1 else { throw KeyImportError.malformedKey("expected exactly one key") }
            publicBlob = try reader.readString()
            encryptedBody = try reader.readString()
            trailer = try reader.readRemainder()
        } catch let error as KeyImportError {
            throw error
        } catch {
            throw .malformedKey("the header is truncated")
        }
    }

    private static func dearmored(_ pem: Data) throws(KeyImportError) -> Data {
        let text = String(bytes: pem, encoding: .utf8) ?? String(bytes: pem, encoding: .isoLatin1) ?? ""
        guard let begin = text.range(of: beginMarker) else {
            if text.contains("-----BEGIN") || text.hasPrefix("PuTTY") {
                throw .unsupportedFormat("only the OpenSSH private key format is supported")
            }
            throw .malformedKey("no OpenSSH private key found")
        }
        guard let end = text.range(of: endMarker, range: begin.upperBound..<text.endIndex) else {
            throw .malformedKey("the key has no end marker")
        }
        let body = text[begin.upperBound..<end.lowerBound].filter { !$0.isWhitespace }
        guard let blob = Data(base64Encoded: String(body)) else { throw .malformedKey("the key is not valid base64") }
        return blob
    }

    func decrypted(passphrase: String?) throws(KeyImportError) -> Data {
        guard isEncrypted else {
            guard kdfName == "none" else { throw .malformedKey("a KDF without a cipher") }
            return encryptedBody
        }
        guard let cipher = KeyCipher.named(cipherName) else { throw .unsupportedEncryption(cipherName) }
        guard kdfName == "bcrypt" else { throw .unsupportedEncryption(kdfName) }
        guard let passphrase, !passphrase.isEmpty else { throw .passphraseRequired }
        guard encryptedBody.count % cipher.blockSize == 0, trailer.count >= cipher.tagLength else {
            throw .malformedKey("the encrypted section has the wrong length")
        }
        let material = try deriveKey(passphrase: passphrase, length: cipher.keyLength + cipher.ivLength)
        let key = material.prefix(cipher.keyLength)
        let nonce = material.suffix(cipher.ivLength)
        return try cipher.decrypt(
            ciphertext: encryptedBody, tag: trailer.prefix(cipher.tagLength), key: Data(key), nonce: Data(nonce)
        )
    }

    private func deriveKey(passphrase: String, length: Int) throws(KeyImportError) -> Data {
        let salt: Data
        let rounds: UInt32
        do {
            var reader = SSHWireReader(kdfOptions)
            salt = try reader.readString()
            rounds = try reader.readUInt32()
        } catch {
            throw .malformedKey("bad KDF options")
        }
        guard !salt.isEmpty, salt.count <= 1024 else { throw .malformedKey("bad KDF salt") }
        guard (1...Self.maxBcryptRounds).contains(rounds) else {
            throw .malformedKey("KDF rounds out of range: \(rounds)")
        }
        return BcryptPBKDF.derive(
            password: Data(passphrase.utf8), salt: salt, keyLength: length, rounds: Int(rounds)
        )
    }

    /// Builds an unencrypted key from a private section without check integers or padding.
    static func unencryptedPEM(privateBody: Data, publicBlob: Data) throws(KeyImportError) -> Data {
        guard let random = Secure.randomBytes(4) else { throw .malformedKey("no randomness") }
        var inner = SSHWireWriter()
        inner.writeRaw(Data(random))
        inner.writeRaw(Data(random))
        inner.writeRaw(privateBody)
        var padded = inner.data
        var padByte: UInt8 = 1
        while padded.count % 8 != 0 {
            padded.append(padByte)
            padByte += 1
        }
        var outer = SSHWireWriter()
        outer.writeRaw(magic)
        outer.writeText("none")
        outer.writeText("none")
        outer.writeString(Data())
        outer.writeUInt32(1)
        outer.writeString(publicBlob)
        outer.writeString(padded)
        return armored(outer.data)
    }

    private static func armored(_ blob: Data) -> Data {
        let encoded = blob.base64EncodedString(options: [.lineLength76Characters, .endLineWithLineFeed])
        let lines = encoded.hasSuffix("\n") ? encoded : encoded + "\n"
        return Data("\(beginMarker)\n\(lines)\(endMarker)\n".utf8)
    }
}
