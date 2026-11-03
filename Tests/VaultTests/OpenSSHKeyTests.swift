import Foundation
import Testing
import Vault

@Suite(.enabled(if: Keygen.isAvailable), .timeLimit(.minutes(3)))
struct OpenSSHKeyTests {
    private func withKeygen(_ body: (Keygen) throws -> Void) throws {
        let keygen = try Keygen()
        defer { keygen.cleanUp() }
        try body(keygen)
    }

    @Test(arguments: [
        ("ed25519", nil as Int?, SSHKeyType.ed25519, "ssh-ed25519"),
        ("ecdsa", 256, .ecdsa, "ecdsa-sha2-nistp256"),
        ("ecdsa", 384, .ecdsa, "ecdsa-sha2-nistp384"),
        ("ecdsa", 521, .ecdsa, "ecdsa-sha2-nistp521"),
        ("rsa", 2048, .rsa, "ssh-rsa"),
    ])
    func unencryptedKeysParseAndMatchKeygen(type: String, bits: Int?, expected: SSHKeyType, algorithm: String) throws {
        try withKeygen { keygen in
            let path = try keygen.generate(type: type, bits: bits, comment: "user@box with spaces")
            let key = try OpenSSHPrivateKey.parse(try Data(contentsOf: path))
            #expect(key.type == expected)
            #expect(key.algorithm == algorithm)
            #expect(key.comment == "user@box with spaces")
            #expect(key.fingerprint == (try keygen.fingerprint(of: path)))
            #expect(key.publicKeyLine == (try keygen.publicLine(of: path)))
        }
    }

    @Test(arguments: [
        "aes256-ctr", "aes128-ctr", "aes192-ctr", "aes256-cbc", "aes128-cbc", "aes192-cbc",
        "aes256-gcm@openssh.com", "aes128-gcm@openssh.com", "chacha20-poly1305@openssh.com",
    ])
    func encryptedKeysDecryptWithEveryCipher(cipher: String) throws {
        try withKeygen { keygen in
            let path = try keygen.generate(type: "ed25519", passphrase: "correct horse", extra: ["-Z", cipher, "-a", "2"])
            let key = try OpenSSHPrivateKey.parse(try Data(contentsOf: path), passphrase: "correct horse")
            #expect(key.fingerprint == (try keygen.fingerprint(of: path)))
        }
    }

    @Test(arguments: ["aes256-ctr", "aes256-cbc", "aes256-gcm@openssh.com", "chacha20-poly1305@openssh.com"])
    func wrongPassphraseIsItsOwnError(cipher: String) throws {
        try withKeygen { keygen in
            let path = try keygen.generate(type: "ed25519", passphrase: "right", extra: ["-Z", cipher, "-a", "2"])
            let pem = try Data(contentsOf: path)
            #expect(throws: KeyImportError.wrongPassphrase) {
                try OpenSSHPrivateKey.parse(pem, passphrase: "wrong")
            }
        }
    }

    @Test func encryptedKeyWithoutPassphraseAsksForOne() throws {
        try withKeygen { keygen in
            let path = try keygen.generate(type: "ed25519", passphrase: "secret", extra: ["-a", "2"])
            let pem = try Data(contentsOf: path)
            #expect(throws: KeyImportError.passphraseRequired) { try OpenSSHPrivateKey.parse(pem) }
            #expect(throws: KeyImportError.passphraseRequired) { try OpenSSHPrivateKey.parse(pem, passphrase: "") }
        }
    }

    @Test func aPassphraseOnAPlainKeyIsIgnored() throws {
        try withKeygen { keygen in
            let path = try keygen.generate(type: "ed25519")
            #expect(throws: Never.self) { try OpenSSHPrivateKey.parse(try Data(contentsOf: path), passphrase: "unused") }
        }
    }

    @Test func defaultRoundsMatchKeygen() throws {
        try withKeygen { keygen in
            let path = try keygen.generate(type: "ed25519", passphrase: "default rounds")
            let key = try OpenSSHPrivateKey.parse(try Data(contentsOf: path), passphrase: "default rounds")
            #expect(key.fingerprint == (try keygen.fingerprint(of: path)))
        }
    }

    @Test(arguments: [("ecdsa", 256), ("rsa", 2048)])
    func encryptedOtherTypesDecrypt(type: String, bits: Int) throws {
        try withKeygen { keygen in
            let path = try keygen.generate(type: type, bits: bits, passphrase: "pass", extra: ["-a", "2"])
            let key = try OpenSSHPrivateKey.parse(try Data(contentsOf: path), passphrase: "pass")
            #expect(key.fingerprint == (try keygen.fingerprint(of: path)))
        }
    }

    @Test(arguments: ["ed25519", "ecdsa", "rsa"])
    func normalizedOutputIsAcceptedByKeygen(type: String) throws {
        try withKeygen { keygen in
            let path = try keygen.generate(type: type, passphrase: "pp", extra: ["-a", "2"])
            let key = try OpenSSHPrivateKey.parse(try Data(contentsOf: path), passphrase: "pp")
            let plain = keygen.directory.appendingPathComponent("plain-\(UUID().uuidString)")
            try key.unencryptedPEM.write(to: plain)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: plain.path)
            let derived = try keygen.run(["-y", "-f", plain.path]).trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(derived.hasPrefix("\(key.algorithm) \(key.publicKeyBlob.base64EncodedString())"))
            #expect(try OpenSSHPrivateKey.parse(key.unencryptedPEM).fingerprint == key.fingerprint)
        }
    }

    @Test func generatedKeysAreValidOpenSSH() throws {
        try withKeygen { keygen in
            let key = try OpenSSHPrivateKey.generateEd25519(comment: "gen test")
            #expect(key.type == .ed25519)
            let path = keygen.directory.appendingPathComponent("generated")
            try key.unencryptedPEM.write(to: path)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
            let derived = try keygen.run(["-y", "-f", path.path]).trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(derived == key.publicKeyLine)
            #expect(try keygen.fingerprint(of: path) == key.fingerprint)
            #expect(try OpenSSHPrivateKey.parse(key.unencryptedPEM).publicKeyLine == key.publicKeyLine)
        }
    }

    @Test func generatedKeysDiffer() throws {
        let first = try OpenSSHPrivateKey.generateEd25519(comment: "")
        let second = try OpenSSHPrivateKey.generateEd25519(comment: "")
        #expect(first.publicKeyBlob != second.publicKeyBlob)
        #expect(!first.publicKeyLine.hasSuffix(" "))
    }

    @Test func descriptionNeverContainsTheSecret() throws {
        let key = try OpenSSHPrivateKey.generateEd25519(comment: "c")
        let body = String(decoding: key.unencryptedPEM, as: UTF8.self)
            .split(separator: "\n").dropFirst().first.map(String.init) ?? "x"
        #expect(!"\(key)".contains(body))
        #expect(!"\(key)".contains("PRIVATE"))
    }
}

/// Bad input must end in a precise error and never a crash.
@Suite(.enabled(if: Keygen.isAvailable), .timeLimit(.minutes(3)))
struct MalformedKeyTests {
    private func validPEM(type: String = "ed25519", passphrase: String = "", extra: [String] = []) throws -> Data {
        let keygen = try Keygen()
        defer { keygen.cleanUp() }
        return try Data(contentsOf: try keygen.generate(type: type, passphrase: passphrase, extra: extra))
    }

    /// Takes apart the armor, applies `change` to the binary blob, and puts it together again.
    private func mutated(_ pem: Data, _ change: (inout Data) -> Void) -> Data {
        let lines = String(decoding: pem, as: UTF8.self).split(separator: "\n").map(String.init)
        var blob = Data(base64Encoded: lines[1..<(lines.count - 1)].joined()) ?? Data()
        change(&blob)
        return Data("\(lines[0])\n\(blob.base64EncodedString())\n\(lines[lines.count - 1])\n".utf8)
    }

    private func expectMalformed(_ pem: Data, passphrase: String? = nil, sourceLocation: SourceLocation = #_sourceLocation) {
        do {
            _ = try OpenSSHPrivateKey.parse(pem, passphrase: passphrase)
            Issue.record("expected a failure", sourceLocation: sourceLocation)
        } catch {
            if case .malformedKey = error { return }
            Issue.record("expected malformedKey, got \(error)", sourceLocation: sourceLocation)
        }
    }

    @Test func emptyAndGarbageInput() {
        expectMalformed(Data())
        expectMalformed(Data("not a key".utf8))
        expectMalformed(Data((0..<512).map { UInt8(truncatingIfNeeded: $0 &* 37) }))
    }

    @Test func missingEndMarker() throws {
        let text = String(decoding: try validPEM(), as: UTF8.self)
            .replacingOccurrences(of: "-----END OPENSSH PRIVATE KEY-----", with: "")
        expectMalformed(Data(text.utf8))
    }

    @Test func invalidBase64() throws {
        let lines = String(decoding: try validPEM(), as: UTF8.self).split(separator: "\n").map(String.init)
        expectMalformed(Data("\(lines[0])\n!!!!\n\(lines[lines.count - 1])\n".utf8))
    }

    @Test func legacyFormatsAreNamedAsSuch() {
        let pem = Data("-----BEGIN RSA PRIVATE KEY-----\nAAAA\n-----END RSA PRIVATE KEY-----\n".utf8)
        #expect(throws: KeyImportError.unsupportedFormat("only the OpenSSH private key format is supported")) {
            try OpenSSHPrivateKey.parse(pem)
        }
        let putty = Data("PuTTY-User-Key-File-3: ssh-ed25519\n".utf8)
        #expect(throws: KeyImportError.self) { try OpenSSHPrivateKey.parse(putty) }
    }

    @Test func truncationAtEveryLengthFailsCleanly() throws {
        let pem = try validPEM()
        var blobLength = 0
        _ = mutated(pem) { blobLength = $0.count }
        for keep in stride(from: 0, to: blobLength, by: 3) {
            let cut = mutated(pem) { $0 = $0.prefix(keep) }
            #expect(throws: KeyImportError.self) { try OpenSSHPrivateKey.parse(cut) }
        }
    }

    @Test func flippedBitsInAPlainKeyAreCaught() throws {
        let pem = try validPEM()
        var blobLength = 0
        _ = mutated(pem) { blobLength = $0.count }
        // Everything but the comment and padding bytes is covered by a check.
        var caught = 0
        var total = 0
        for index in stride(from: 16, to: blobLength - 16, by: 5) {
            let bad = mutated(pem) { $0[index] ^= 0x40 }
            total += 1
            if (try? OpenSSHPrivateKey.parse(bad)) == nil { caught += 1 }
        }
        #expect(caught == total)
    }

    @Test func ed25519WithAMismatchedPublicKeyIsRejected() throws {
        let pem = try validPEM()
        // The public key stored in the private section starts 32+4 bytes before the secret's end;
        // flipping the seed's first byte is enough to make the derived public key differ.
        let bad = mutated(pem) { blob in
            let needle = Data("ssh-ed25519".utf8)
            let second = blob.range(of: needle, in: (blob.range(of: needle)?.upperBound ?? 0)..<blob.endIndex)
            let seedStart = (second?.upperBound ?? 0) + 4 + 32 + 4
            blob[seedStart] ^= 1
        }
        expectMalformed(bad)
    }

    @Test func encryptedKeyWithDamagedCiphertextIsNotAWrongKeyCrash() throws {
        let pem = try validPEM(passphrase: "p", extra: ["-a", "2"])
        let bad = mutated(pem) { blob in blob[blob.count - 5] ^= 1 }
        #expect(throws: KeyImportError.self) { try OpenSSHPrivateKey.parse(bad, passphrase: "p") }
    }

    @Test func absurdKDFRoundsAreRefused() throws {
        let pem = try validPEM(passphrase: "p", extra: ["-a", "2"])
        let bad = mutated(pem) { blob in
            // Rounds follow "bcrypt", a length and a 16 byte salt.
            guard let kdf = blob.range(of: Data("bcrypt".utf8)) else { return }
            let rounds = kdf.upperBound + 4 + 4 + 16
            blob.replaceSubrange(rounds..<(rounds + 4), with: [0xFF, 0xFF, 0xFF, 0xFF])
        }
        expectMalformed(bad, passphrase: "p")
    }

    @Test func unknownCipherAndKDFAreNamed() throws {
        let pem = try validPEM(passphrase: "p", extra: ["-a", "2"])
        let unknownCipher = mutated(pem) { blob in
            if let range = blob.range(of: Data("aes256-ctr".utf8)) { blob.replaceSubrange(range, with: Data("xxx256-ctr".utf8)) }
        }
        #expect(throws: KeyImportError.unsupportedEncryption("xxx256-ctr")) {
            try OpenSSHPrivateKey.parse(unknownCipher, passphrase: "p")
        }
        let unknownKDF = mutated(pem) { blob in
            if let range = blob.range(of: Data("bcrypt".utf8)) { blob.replaceSubrange(range, with: Data("scrypt".utf8)) }
        }
        #expect(throws: KeyImportError.unsupportedEncryption("scrypt")) {
            try OpenSSHPrivateKey.parse(unknownKDF, passphrase: "p")
        }
    }

    @Test func securityKeyTypesAreNamed() throws {
        var body = Data()
        func put(_ text: String, into data: inout Data) {
            let bytes = Data(text.utf8)
            withUnsafeBytes(of: UInt32(bytes.count).bigEndian) { data.append(contentsOf: $0) }
            data.append(bytes)
        }
        var blob = Data("openssh-key-v1\0".utf8)
        put("none", into: &blob)
        put("none", into: &blob)
        put("", into: &blob)
        withUnsafeBytes(of: UInt32(1).bigEndian) { blob.append(contentsOf: $0) }
        put("publickey", into: &blob)
        body.append(contentsOf: [1, 2, 3, 4, 1, 2, 3, 4])
        put("sk-ssh-ed25519@openssh.com", into: &body)
        withUnsafeBytes(of: UInt32(body.count).bigEndian) { blob.append(contentsOf: $0) }
        blob.append(body)
        let pem = "-----BEGIN OPENSSH PRIVATE KEY-----\n\(blob.base64EncodedString())\n-----END OPENSSH PRIVATE KEY-----\n"
        #expect(throws: KeyImportError.unsupportedKeyType("sk-ssh-ed25519@openssh.com")) {
            try OpenSSHPrivateKey.parse(Data(pem.utf8))
        }
    }
}
