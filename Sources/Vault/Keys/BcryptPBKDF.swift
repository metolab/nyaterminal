import COpenSSL
import Foundation

/// OpenBSD's `bcrypt_pbkdf`, the key derivation of encrypted OpenSSH private keys.
///
/// OpenSSL has Blowfish but not its expensive key schedule, so that is implemented here. Written over
/// unsafe pointers because even an unoptimized build has to get through millions of rounds.
enum BcryptPBKDF {
    private static let hashSize = 32

    static func derive(password: Data, salt: Data, keyLength: Int, rounds: Int) -> Data {
        var key = Data(count: keyLength)
        let stride = (keyLength + hashSize - 1) / hashSize
        var amount = (keyLength + stride - 1) / stride
        let passwordHash = sha512(password)
        var remaining = keyLength
        var counter: UInt32 = 1
        while remaining > 0 {
            var salted = salt
            withUnsafeBytes(of: counter.bigEndian) { salted.append(contentsOf: $0) }
            let block = deriveBlock(passwordHash: passwordHash, firstSalt: sha512(salted), rounds: rounds)
            amount = min(amount, remaining)
            var written = 0
            for index in 0..<amount {
                let target = index * stride + Int(counter - 1)
                if target >= keyLength { break }
                key[target] = block[index]
                written += 1
            }
            remaining -= written
            counter += 1
        }
        return key
    }

    private static func deriveBlock(passwordHash: [UInt8], firstSalt: [UInt8], rounds: Int) -> [UInt8] {
        var output = bcryptHash(passwordHash: passwordHash, saltHash: firstSalt)
        var previous = output
        for _ in 1..<max(rounds, 1) {
            previous = bcryptHash(passwordHash: passwordHash, saltHash: sha512(Data(previous)))
            for index in output.indices { output[index] ^= previous[index] }
        }
        return output
    }

    private static func bcryptHash(passwordHash: [UInt8], saltHash: [UInt8]) -> [UInt8] {
        let state = BlowfishState()
        state.expand(data: saltHash, key: passwordHash)
        for _ in 0..<64 {
            state.expandKeyOnly(saltHash)
            state.expandKeyOnly(passwordHash)
        }
        var words = stride(from: 0, to: 32, by: 4).map { start -> UInt32 in
            let text = Array("OxychromaticBlowfishSwatDynamite".utf8)
            return UInt32(text[start]) << 24 | UInt32(text[start + 1]) << 16
                | UInt32(text[start + 2]) << 8 | UInt32(text[start + 3])
        }
        for _ in 0..<64 {
            for block in stride(from: 0, to: words.count, by: 2) {
                let (left, right) = state.encrypt(words[block], words[block + 1])
                words[block] = left
                words[block + 1] = right
            }
        }
        return words.flatMap { word in
            [UInt8(word & 0xFF), UInt8((word >> 8) & 0xFF), UInt8((word >> 16) & 0xFF), UInt8(word >> 24)]
        }
    }

    private static func sha512(_ data: Data) -> [UInt8] {
        var digest = [UInt8](repeating: 0, count: 64)
        var length: UInt32 = 0
        data.withUnsafeBytes { raw in
            _ = EVP_Digest(raw.baseAddress, raw.count, &digest, &length, EVP_sha512(), nil)
        }
        return digest
    }
}

/// A Blowfish state whose tables are in one stable allocation.
private final class BlowfishState {
    private static let boxEntries = 4 * 256
    private let box: UnsafeMutablePointer<UInt32>
    private let subkeys: UnsafeMutablePointer<UInt32>

    init() {
        box = .allocate(capacity: Self.boxEntries)
        subkeys = .allocate(capacity: 18)
        BlowfishTables.initialS.withUnsafeBufferPointer { source in
            if let base = source.baseAddress { box.initialize(from: base, count: Self.boxEntries) }
        }
        BlowfishTables.initialP.withUnsafeBufferPointer { source in
            if let base = source.baseAddress { subkeys.initialize(from: base, count: 18) }
        }
    }

    deinit {
        box.deallocate()
        subkeys.deallocate()
    }

    @inline(__always)
    func encrypt(_ inLeft: UInt32, _ inRight: UInt32) -> (UInt32, UInt32) {
        var left = inLeft ^ subkeys[0]
        var right = inRight
        var round = 1
        while round <= 16 {
            right ^= feistel(left) ^ subkeys[round]
            left ^= feistel(right) ^ subkeys[round + 1]
            round += 2
        }
        return (right ^ subkeys[17], left)
    }

    @inline(__always)
    private func feistel(_ value: UInt32) -> UInt32 {
        let first = box[Int(value >> 24)]
        let second = box[256 + Int((value >> 16) & 0xFF)]
        let third = box[512 + Int((value >> 8) & 0xFF)]
        let fourth = box[768 + Int(value & 0xFF)]
        return (first &+ second) ^ third &+ fourth
    }

    /// Mixes `key` into the subkeys, then replaces all tables, with `data` salting each block.
    func expand(data: [UInt8], key: [UInt8]) {
        mixIntoSubkeys(key)
        var position = 0
        var left: UInt32 = 0
        var right: UInt32 = 0
        replaceTables { index in
            _ = index
            left ^= Self.nextWord(data, &position)
            right ^= Self.nextWord(data, &position)
            (left, right) = self.encrypt(left, right)
            return (left, right)
        }
    }

    /// The same with no salt, the "0" in eksblowfish's `expand0state`.
    func expandKeyOnly(_ key: [UInt8]) {
        mixIntoSubkeys(key)
        var left: UInt32 = 0
        var right: UInt32 = 0
        replaceTables { _ in
            (left, right) = self.encrypt(left, right)
            return (left, right)
        }
    }

    private func mixIntoSubkeys(_ key: [UInt8]) {
        var position = 0
        for index in 0..<18 { subkeys[index] ^= Self.nextWord(key, &position) }
    }

    private func replaceTables(_ next: (Int) -> (UInt32, UInt32)) {
        for index in stride(from: 0, to: 18, by: 2) {
            (subkeys[index], subkeys[index + 1]) = next(index)
        }
        for index in stride(from: 0, to: Self.boxEntries, by: 2) {
            (box[index], box[index + 1]) = next(index)
        }
    }

    private static func nextWord(_ bytes: [UInt8], _ position: inout Int) -> UInt32 {
        var word: UInt32 = 0
        for _ in 0..<4 {
            word = word << 8 | UInt32(bytes[position])
            position = (position + 1) % bytes.count
        }
        return word
    }
}
