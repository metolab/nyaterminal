import COpenSSL
import Foundation

/// The ciphers OpenSSH can encrypt a private key with, through OpenSSL.
struct KeyCipher {
    enum Mode {
        case ctr, cbc, gcm, chacha20Poly1305
    }

    let keyLength: Int
    let ivLength: Int
    let blockSize: Int
    let tagLength: Int
    let mode: Mode

    static func named(_ name: String) -> KeyCipher? {
        switch name {
        case "aes128-ctr": KeyCipher(keyLength: 16, ivLength: 16, blockSize: 16, tagLength: 0, mode: .ctr)
        case "aes192-ctr": KeyCipher(keyLength: 24, ivLength: 16, blockSize: 16, tagLength: 0, mode: .ctr)
        case "aes256-ctr": KeyCipher(keyLength: 32, ivLength: 16, blockSize: 16, tagLength: 0, mode: .ctr)
        case "aes128-cbc": KeyCipher(keyLength: 16, ivLength: 16, blockSize: 16, tagLength: 0, mode: .cbc)
        case "aes192-cbc": KeyCipher(keyLength: 24, ivLength: 16, blockSize: 16, tagLength: 0, mode: .cbc)
        case "aes256-cbc": KeyCipher(keyLength: 32, ivLength: 16, blockSize: 16, tagLength: 0, mode: .cbc)
        case "aes128-gcm@openssh.com": KeyCipher(keyLength: 16, ivLength: 12, blockSize: 16, tagLength: 16, mode: .gcm)
        case "aes256-gcm@openssh.com": KeyCipher(keyLength: 32, ivLength: 12, blockSize: 16, tagLength: 16, mode: .gcm)
        case "chacha20-poly1305@openssh.com":
            KeyCipher(keyLength: 64, ivLength: 0, blockSize: 8, tagLength: 16, mode: .chacha20Poly1305)
        default: nil
        }
    }

    /// Decrypts `ciphertext`. A wrong key shows up as a bad `tag` here, or for modes without a tag as
    /// garbage that the check integers catch afterwards.
    func decrypt(ciphertext: Data, tag: Data, key: Data, nonce: Data) throws(KeyImportError) -> Data {
        switch mode {
        case .ctr: return try cryptBlock(aesCipher(keyLength, .ctr), ciphertext, key: key, nonce: nonce)
        case .cbc: return try cryptBlock(aesCipher(keyLength, .cbc), ciphertext, key: key, nonce: nonce)
        case .gcm: return try decryptGCM(ciphertext: ciphertext, tag: tag, key: key, nonce: nonce)
        case .chacha20Poly1305: return try decryptChaCha(ciphertext: ciphertext, tag: tag, key: key)
        }
    }

    private func aesCipher(_ length: Int, _ mode: Mode) -> OpaquePointer? {
        switch (length, mode) {
        case (16, .ctr): EVP_aes_128_ctr()
        case (24, .ctr): EVP_aes_192_ctr()
        case (32, .ctr): EVP_aes_256_ctr()
        case (16, .cbc): EVP_aes_128_cbc()
        case (24, .cbc): EVP_aes_192_cbc()
        case (32, .cbc): EVP_aes_256_cbc()
        case (16, .gcm): EVP_aes_128_gcm()
        case (32, .gcm): EVP_aes_256_gcm()
        default: nil
        }
    }

    private func cryptBlock(
        _ cipher: OpaquePointer?, _ input: Data, key: Data, nonce: Data
    ) throws(KeyImportError) -> Data {
        guard let context = EVP_CIPHER_CTX_new() else { throw .malformedKey("cannot create a cipher") }
        defer { EVP_CIPHER_CTX_free(context) }
        var keyBytes = [UInt8](key)
        var nonceBytes = [UInt8](nonce)
        defer { Secure.wipe(&keyBytes) }
        guard EVP_DecryptInit_ex(context, cipher, nil, keyBytes, nonceBytes) == 1,
              EVP_CIPHER_CTX_set_padding(context, 0) == 1 else {
            throw .malformedKey("cannot set up the cipher")
        }
        nonceBytes.removeAll()
        return try update(context, input)
    }

    private func decryptGCM(ciphertext: Data, tag: Data, key: Data, nonce: Data) throws(KeyImportError) -> Data {
        guard let context = EVP_CIPHER_CTX_new() else { throw .malformedKey("cannot create a cipher") }
        defer { EVP_CIPHER_CTX_free(context) }
        var keyBytes = [UInt8](key)
        defer { Secure.wipe(&keyBytes) }
        guard EVP_DecryptInit_ex(context, aesCipher(keyLength, .gcm), nil, keyBytes, [UInt8](nonce)) == 1 else {
            throw .malformedKey("cannot set up the cipher")
        }
        var plain = try update(context, ciphertext)
        var tagBytes = [UInt8](tag)
        guard EVP_CIPHER_CTX_ctrl(context, EVP_CTRL_GCM_SET_TAG, Int32(tag.count), &tagBytes) == 1 else {
            throw .malformedKey("cannot set the tag")
        }
        var last = [UInt8](repeating: 0, count: 32)
        var lastLength: Int32 = 0
        guard EVP_DecryptFinal_ex(context, &last, &lastLength) == 1 else { throw .wrongPassphrase }
        plain.append(last, count: Int(lastLength))
        return plain
    }

    /// `chacha20-poly1305@openssh.com`, for the private key blob: the second half of the key would
    /// encrypt a packet length, which keys do not have. Block 0 gives the Poly1305 key, and the text
    /// starts at block 1. The nonce is the packet number, which here is 0.
    private func decryptChaCha(ciphertext: Data, tag: Data, key: Data) throws(KeyImportError) -> Data {
        let mainKey = key.prefix(32)
        let polyKey = try chacha(Data(count: 32), key: mainKey, counter: 0)
        let expected = try poly1305(ciphertext, key: polyKey)
        guard Secure.equal(expected, tag) else { throw .wrongPassphrase }
        return try chacha(ciphertext, key: mainKey, counter: 1)
    }

    private func chacha(_ input: Data, key: Data, counter: UInt8) throws(KeyImportError) -> Data {
        var nonce = Data(count: 16)
        nonce[0] = counter
        return try cryptBlock(EVP_chacha20(), input, key: key, nonce: nonce)
    }

    private func poly1305(_ input: Data, key: Data) throws(KeyImportError) -> Data {
        guard let algorithm = EVP_MAC_fetch(nil, "POLY1305", nil) else { throw .malformedKey("no Poly1305") }
        defer { EVP_MAC_free(algorithm) }
        guard let context = EVP_MAC_CTX_new(algorithm) else { throw .malformedKey("no Poly1305 context") }
        defer { EVP_MAC_CTX_free(context) }
        var keyBytes = [UInt8](key)
        defer { Secure.wipe(&keyBytes) }
        var out = [UInt8](repeating: 0, count: 16)
        var outLength = 0
        let good = input.withUnsafeBytes { raw in
            EVP_MAC_init(context, keyBytes, keyBytes.count, nil) == 1
                && EVP_MAC_update(context, raw.bindMemory(to: UInt8.self).baseAddress, raw.count) == 1
                && EVP_MAC_final(context, &out, &outLength, out.count) == 1
        }
        guard good else { throw .malformedKey("Poly1305 failed") }
        return Data(out.prefix(outLength))
    }

    private func update(_ context: OpaquePointer, _ input: Data) throws(KeyImportError) -> Data {
        var output = [UInt8](repeating: 0, count: input.count + 32)
        var length: Int32 = 0
        let good = input.withUnsafeBytes { raw in
            raw.isEmpty || EVP_DecryptUpdate(
                context, &output, &length, raw.bindMemory(to: UInt8.self).baseAddress, Int32(raw.count)
            ) == 1
        }
        guard good else { throw .malformedKey("decryption failed") }
        return Data(output.prefix(Int(length)))
    }
}

enum Secure {
    /// Overwrites a buffer that held a secret. Swift values can be copied, so this reduces how long
    /// a secret stays around, but it is not a guarantee.
    static func wipe(_ bytes: inout [UInt8]) {
        bytes.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            OPENSSL_cleanse(base, raw.count)
        }
    }

    static func equal(_ left: Data, _ right: Data) -> Bool {
        guard left.count == right.count else { return false }
        return zip(left, right).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    static func randomBytes(_ count: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: count)
        return RAND_bytes(&bytes, Int32(count)) == 1 ? bytes : nil
    }

    static func sha256(_ data: Data) -> Data {
        var digest = [UInt8](repeating: 0, count: 32)
        var length: UInt32 = 0
        data.withUnsafeBytes { raw in
            _ = EVP_Digest(raw.baseAddress, raw.count, &digest, &length, EVP_sha256(), nil)
        }
        return Data(digest)
    }
}
