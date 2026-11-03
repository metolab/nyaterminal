import Foundation

/// Reads the SSH wire encoding (RFC 4251). Running past the end is an error, never a crash.
struct SSHWireReader {
    private let bytes: Data
    private var position: Int

    struct Truncated: Error {}

    init(_ data: Data) {
        bytes = Data(data)
        position = 0
    }

    var remaining: Int { bytes.count - position }

    mutating func readUInt32() throws -> UInt32 {
        let raw = try readBytes(4)
        return raw.reduce(0) { $0 << 8 | UInt32($1) }
    }

    mutating func readBytes(_ count: Int) throws -> Data {
        guard count >= 0, count <= remaining else { throw Truncated() }
        let start = bytes.startIndex + position
        position += count
        return bytes.subdata(in: start..<(start + count))
    }

    mutating func readString() throws -> Data {
        try readBytes(Int(try readUInt32()))
    }

    mutating func readText() throws -> String {
        // Comments may be in any encoding. They are for people, so keep what can be shown.
        let bytes = try readString()
        return String(bytes: bytes, encoding: .utf8) ?? String(bytes: bytes, encoding: .isoLatin1) ?? ""
    }

    mutating func readRemainder() throws -> Data {
        try readBytes(remaining)
    }
}

/// Writes the SSH wire encoding.
struct SSHWireWriter {
    private(set) var data = Data()

    mutating func writeUInt32(_ value: UInt32) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    mutating func writeRaw(_ bytes: Data) {
        data.append(bytes)
    }

    mutating func writeString(_ bytes: Data) {
        writeUInt32(UInt32(bytes.count))
        data.append(bytes)
    }

    mutating func writeText(_ text: String) {
        writeString(Data(text.utf8))
    }
}
