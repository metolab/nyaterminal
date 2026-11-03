import COpenSSL
import Foundation

/// Checks that the private half of a key is well formed and really belongs to its public half.
enum KeyMaterial {
    static func type(ofAlgorithm algorithm: String) throws(KeyImportError) -> SSHKeyType {
        switch algorithm {
        case "ssh-ed25519": .ed25519
        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521": .ecdsa
        case "ssh-rsa": .rsa
        default: throw .unsupportedKeyType(algorithm)
        }
    }

    /// Reads the type's fields from `reader`, and returns the public blob they imply.
    static func validate(type: SSHKeyType, algorithm: String, reader: inout SSHWireReader) throws -> Data {
        switch type {
        case .ed25519: try validateEd25519(&reader)
        case .ecdsa: try validateECDSA(algorithm: algorithm, &reader)
        case .rsa: try validateRSA(&reader)
        }
    }

    private static func validateEd25519(_ reader: inout SSHWireReader) throws -> Data {
        let publicKey = try reader.readString()
        let secret = try reader.readString()
        guard publicKey.count == 32, secret.count == 64, secret.suffix(32) == publicKey else {
            throw KeyImportError.malformedKey("bad Ed25519 field sizes")
        }
        guard try Ed25519.publicKey(seed: secret.prefix(32)) == publicKey else {
            throw KeyImportError.malformedKey("the Ed25519 public key does not match the private key")
        }
        return Ed25519.publicBlob(publicKey)
    }

    private static func validateECDSA(algorithm: String, _ reader: inout SSHWireReader) throws -> Data {
        let curve = try reader.readText()
        let point = try reader.readString()
        let scalar = try reader.readString()
        guard algorithm == "ecdsa-sha2-\(curve)", let nid = curveNID(curve) else {
            throw KeyImportError.malformedKey("the ECDSA curve does not match the key type")
        }
        guard try ecdsaPointMatches(nid: nid, point: point, scalar: scalar) else {
            throw KeyImportError.malformedKey("the ECDSA public key does not match the private key")
        }
        var blob = SSHWireWriter()
        blob.writeText(algorithm)
        blob.writeText(curve)
        blob.writeString(point)
        return blob.data
    }

    private static func curveNID(_ curve: String) -> Int32? {
        switch curve {
        case "nistp256": NID_X9_62_prime256v1
        case "nistp384": NID_secp384r1
        case "nistp521": NID_secp521r1
        default: nil
        }
    }

    private static func ecdsaPointMatches(nid: Int32, point: Data, scalar: Data) throws -> Bool {
        guard let group = EC_GROUP_new_by_curve_name(nid), let context = BN_CTX_new(),
              let given = EC_POINT_new(group), let derived = EC_POINT_new(group) else {
            throw KeyImportError.malformedKey("cannot set up the curve")
        }
        defer {
            EC_POINT_free(given)
            EC_POINT_free(derived)
            BN_CTX_free(context)
            EC_GROUP_free(group)
        }
        let scalarNumber = try bigNumber(scalar)
        defer { BN_clear_free(scalarNumber) }
        let parsed = point.withUnsafeBytes { raw in
            EC_POINT_oct2point(group, given, raw.bindMemory(to: UInt8.self).baseAddress, raw.count, context) == 1
        }
        guard parsed, EC_POINT_mul(group, derived, scalarNumber, nil, nil, context) == 1 else { return false }
        return EC_POINT_cmp(group, given, derived, context) == 0
    }

    private static func validateRSA(_ reader: inout SSHWireReader) throws -> Data {
        let modulus = try reader.readString()
        let exponent = try reader.readString()
        let privateExponent = try reader.readString()
        let inverse = try reader.readString()
        let first = try reader.readString()
        let second = try reader.readString()
        let fields = [modulus, exponent, privateExponent, inverse, first, second]
        guard try rsaFieldsAreConsistent(fields) else {
            throw KeyImportError.malformedKey("the RSA fields are inconsistent")
        }
        var blob = SSHWireWriter()
        blob.writeText("ssh-rsa")
        blob.writeString(exponent)
        blob.writeString(modulus)
        return blob.data
    }

    /// `fields` are n, e, d, iqmp, p, q.
    private static func rsaFieldsAreConsistent(_ fields: [Data]) throws -> Bool {
        guard let context = BN_CTX_new(), let product = BN_new(), let remainder = BN_new() else {
            throw KeyImportError.malformedKey("no memory")
        }
        defer {
            BN_CTX_free(context)
            BN_clear_free(product)
            BN_clear_free(remainder)
        }
        let numbers = try fields.map(bigNumber)
        defer { numbers.forEach { BN_clear_free($0) } }
        // n = p * q, and iqmp * q = 1 (mod p). A damaged private exponent would pass these, and a
        // signature made with it would then be refused by the server like any other wrong key.
        guard BN_mul(product, numbers[4], numbers[5], context) == 1, BN_cmp(product, numbers[0]) == 0,
              BN_mod_mul(remainder, numbers[3], numbers[5], numbers[4], context) == 1 else {
            return false
        }
        return BN_is_one(remainder) == 1
    }

    private static func bigNumber(_ bytes: Data) throws -> OpaquePointer {
        let number = bytes.withUnsafeBytes { raw in
            BN_bin2bn(raw.bindMemory(to: UInt8.self).baseAddress, Int32(raw.count), nil)
        }
        guard let number else { throw KeyImportError.malformedKey("bad big number") }
        return number
    }
}

enum Ed25519 {
    static func publicKey(seed: Data) throws(KeyImportError) -> Data {
        let key = [UInt8](seed).withUnsafeBufferPointer {
            EVP_PKEY_new_raw_private_key(EVP_PKEY_ED25519, nil, $0.baseAddress, $0.count)
        }
        guard let key else { throw .malformedKey("bad Ed25519 seed") }
        defer { EVP_PKEY_free(key) }
        return try rawPublic(key)
    }

    static func rawPublic(_ key: OpaquePointer) throws(KeyImportError) -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        var length = 32
        guard EVP_PKEY_get_raw_public_key(key, &bytes, &length) == 1 else {
            throw .malformedKey("cannot read the Ed25519 public key")
        }
        return Data(bytes)
    }

    static func publicBlob(_ publicKey: Data) -> Data {
        var blob = SSHWireWriter()
        blob.writeText("ssh-ed25519")
        blob.writeString(publicKey)
        return blob.data
    }

    /// Generates a new key, in unencrypted OpenSSH format.
    static func generate(comment: String) throws(KeyImportError) -> OpenSSHPrivateKey {
        guard var seed = Secure.randomBytes(32) else { throw .malformedKey("no randomness") }
        defer { Secure.wipe(&seed) }
        let publicKey = try publicKey(seed: Data(seed))
        var body = SSHWireWriter()
        body.writeText("ssh-ed25519")
        body.writeString(publicKey)
        body.writeString(Data(seed) + publicKey)
        body.writeText(comment)
        let blob = publicBlob(publicKey)
        let pem = try OpenSSHContainer.unencryptedPEM(privateBody: body.data, publicBlob: blob)
        return OpenSSHPrivateKey(
            type: .ed25519, algorithm: "ssh-ed25519", publicKeyBlob: blob, comment: comment, unencryptedPEM: pem
        )
    }
}

public extension OpenSSHPrivateKey {
    /// Generates a new Ed25519 key.
    static func generateEd25519(comment: String) throws(KeyImportError) -> OpenSSHPrivateKey {
        try Ed25519.generate(comment: comment)
    }
}
