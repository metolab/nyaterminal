import Foundation

// bincode 2 with `config::standard()`, as herdr encodes its endpoint messages through serde: integers wider than a byte
// are varints, little endian; `u8` and `bool` are one byte; strings, byte vectors and sequences are a varint length
// then their contents; `Option` is a 0 or 1 byte then the value; an enum is its variant index as a varint `u32` then
// the variant's fields; a struct or tuple is its fields in order with nothing between. The format is not
// self-describing, so a reader has to know every type it reads past.

/// Why a bincode payload could not be read.
enum BincodeError: Error, Equatable {
    /// The input ended inside a value.
    case truncated
    /// The bytes are not a value of the expected type.
    case invalid(String)
}

/// Appends bincode values to `data`.
struct BincodeWriter {
    private(set) var data = Data()

    // A varint fits in one byte up to 250; above that a marker byte says how wide the little-endian value is.
    private static let singleByteMax: UInt64 = 250
    private static let u16Marker: UInt8 = 251
    private static let u32Marker: UInt8 = 252
    private static let u64Marker: UInt8 = 253

    mutating func u8(_ value: UInt8) {
        data.append(value)
    }

    mutating func bool(_ value: Bool) {
        data.append(value ? 1 : 0)
    }

    mutating func u16(_ value: UInt16) {
        u64(UInt64(value))
    }

    mutating func u32(_ value: UInt32) {
        u64(UInt64(value))
    }

    /// The thresholds go by value, not by declared width, so one function serves every unsigned width.
    mutating func u64(_ value: UInt64) {
        if value <= Self.singleByteMax {
            data.append(UInt8(value))
        } else if value <= UInt64(UInt16.max) {
            data.append(Self.u16Marker)
            appendLittleEndian(value, bytes: 2)
        } else if value <= UInt64(UInt32.max) {
            data.append(Self.u32Marker)
            appendLittleEndian(value, bytes: 4)
        } else {
            data.append(Self.u64Marker)
            appendLittleEndian(value, bytes: 8)
        }
    }

    /// Zigzag, then a varint `u32`.
    mutating func i32(_ value: Int32) {
        let bits = UInt32(bitPattern: value)
        u32(value < 0 ? ~bits &* 2 &+ 1 : bits &* 2)
    }

    /// An enum's variant index.
    mutating func variant(_ index: UInt32) {
        u32(index)
    }

    mutating func length(_ count: Int) {
        u64(UInt64(count))
    }

    mutating func string(_ value: String) {
        let utf8 = Array(value.utf8)
        length(utf8.count)
        data.append(contentsOf: utf8)
    }

    /// `Vec<u8>` and `serialize_bytes` have the same layout: a length, then the bytes.
    mutating func bytes(_ value: Data) {
        length(value.count)
        data.append(value)
    }

    /// A Rust `char`: one Unicode scalar as its UTF-8 bytes, with no length.
    mutating func char(_ scalar: Unicode.Scalar) {
        data.append(contentsOf: Array(String(scalar).utf8))
    }

    mutating func option<T>(_ value: T?, _ write: (inout BincodeWriter, T) -> Void) {
        guard let value else {
            data.append(0)
            return
        }
        data.append(1)
        write(&self, value)
    }

    mutating func sequence<T>(_ values: [T], _ write: (inout BincodeWriter, T) -> Void) {
        length(values.count)
        for value in values { write(&self, value) }
    }

    private mutating func appendLittleEndian(_ value: UInt64, bytes: Int) {
        for index in 0..<bytes { data.append(UInt8(truncatingIfNeeded: value >> (8 * index))) }
    }
}

/// Reads bincode values from `data`, front to back. Every length is checked against what is left before anything is
/// allocated for it, so a forged length fails instead of reserving memory.
struct BincodeReader {
    private let data: Data
    private var position: Data.Index

    init(_ data: Data) {
        self.data = data
        position = data.startIndex
    }

    var remaining: Int { data.endIndex - position }
    var isAtEnd: Bool { position == data.endIndex }

    /// Throws unless everything was read. herdr rejects trailing bytes too, and they mean a field was misread.
    func finish() throws {
        if !isAtEnd { throw BincodeError.invalid("\(remaining) trailing bytes") }
    }

    mutating func u8() throws -> UInt8 {
        guard position < data.endIndex else { throw BincodeError.truncated }
        defer { position += 1 }
        return data[position]
    }

    mutating func bool() throws -> Bool {
        switch try u8() {
        case 0: return false
        case 1: return true
        case let other: throw BincodeError.invalid("bool \(other)")
        }
    }

    mutating func u16() throws -> UInt16 {
        UInt16(try varint(widest: 2))
    }

    mutating func u32() throws -> UInt32 {
        UInt32(try varint(widest: 4))
    }

    mutating func u64() throws -> UInt64 {
        try varint(widest: 8)
    }

    mutating func i32() throws -> Int32 {
        let zigzag = try u32()
        let half = Int32(bitPattern: zigzag >> 1)
        return zigzag & 1 == 0 ? half : ~half
    }

    mutating func variant() throws -> UInt32 {
        try u32()
    }

    /// A length of something whose elements take at least a byte each, so it can be no more than what is left.
    mutating func length() throws -> Int {
        let length = try u64()
        guard length <= UInt64(remaining) else { throw BincodeError.truncated }
        return Int(length)
    }

    mutating func bytes() throws -> Data {
        let count = try length()
        defer { position += count }
        return Data(data[position..<position + count])
    }

    mutating func string() throws -> String {
        let count = try length()
        // Strict, as Rust is: Foundation's decoding would drop a leading byte order mark, and the standard library's
        // would repair bad bytes instead of failing.
        var bytes = data[position..<position + count].makeIterator()
        var decoder = UTF8()
        var scalars = String.UnicodeScalarView()
        while true {
            switch decoder.decode(&bytes) {
            case let .scalarValue(scalar): scalars.append(scalar)
            case .emptyInput:
                position += count
                return String(scalars)
            case .error: throw BincodeError.invalid("string is not UTF-8")
            }
        }
    }

    mutating func option<T>(_ read: (inout BincodeReader) throws -> T) throws -> T? {
        switch try u8() {
        case 0: return nil
        case 1: return try read(&self)
        case let other: throw BincodeError.invalid("option tag \(other)")
        }
    }

    mutating func sequence<T>(_ read: (inout BincodeReader) throws -> T) throws -> [T] {
        let count = try length()
        var values: [T] = []
        values.reserveCapacity(count)
        for _ in 0..<count { values.append(try read(&self)) }
        return values
    }

    /// bincode accepts a value written wider than it needs, so this does too; a marker for a width beyond the type's
    /// is invalid, as are the markers for `u128` and the reserved 255.
    private mutating func varint(widest: Int) throws -> UInt64 {
        let first = try u8()
        let width: Int
        switch first {
        case 0...250: return UInt64(first)
        case 251: width = 2
        case 252: width = 4
        case 253: width = 8
        default: throw BincodeError.invalid("varint marker \(first)")
        }
        guard width <= widest else { throw BincodeError.invalid("varint of \(width) bytes for a \(widest)-byte value") }
        guard remaining >= width else { throw BincodeError.truncated }
        var value: UInt64 = 0
        for index in 0..<width { value |= UInt64(data[position + index]) << (8 * index) }
        position += width
        return value
    }
}
