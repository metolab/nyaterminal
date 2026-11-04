import Foundation

/// Where a machine stands in the list, as a key that sorts: fractional indexing, as Figma's and Linear's lists have it. Moving a
/// machine gives it a key between its new neighbours' and changes nothing else, so a move is an edit of that one machine, which
/// iCloud carries as it carries a rename.
///
/// A key is a place in an order every device shares, not "after that machine": a device that does not have a machine, because it is
/// only on another device or has not arrived yet, still puts the others in the same order, and a machine only on this device sits
/// among the synced ones where it was put. Two devices that make the same key at once tie, and the tie goes by id
/// (`Host.sortsBefore`), so they still agree.
///
/// Digits are base 62 in ASCII order, compared byte by byte. A key never ends in the lowest digit, so there is always room before it.
public struct SortKey: Hashable, Comparable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String

    private static let digits = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz".utf8)
    private static let zero = digits[0]

    /// A key as stored, or `nil` for one that is not a key: empty, with a character outside the digits, or ending in the lowest.
    public init?(rawValue: String) {
        let bytes = Array(rawValue.utf8)
        guard let last = bytes.last, last != Self.zero, bytes.allSatisfy(Self.digits.contains) else { return nil }
        self.rawValue = rawValue
    }

    /// Digits only, which are ASCII.
    private init(bytes: [UInt8]) {
        rawValue = String(bytes.map { Character(Unicode.Scalar($0)) })
    }

    public static func < (lhs: SortKey, rhs: SortKey) -> Bool {
        lhs.rawValue.utf8.lexicographicallyPrecedes(rhs.rawValue.utf8)
    }

    public var description: String { rawValue }

    /// A key after `lower` and before `upper`, either open. `nil` when the bounds are not in order, which two devices' keys made at
    /// once can leave: the caller makes new keys for the whole list then.
    public static func between(_ lower: SortKey?, _ upper: SortKey?) -> SortKey? {
        if let lower, let upper, !(lower < upper) { return nil }
        let bytes = midpoint(Array((lower?.rawValue ?? "").utf8), upper.map { Array($0.rawValue.utf8) })
        return SortKey(bytes: bytes)
    }

    /// `count` keys in order, after `lower` and before `upper`, spread over the room by halving it, so that they stay short: one
    /// after another, each only halving what was left above the last, a list of 200 ended in keys of 40 digits. Empty when there is
    /// no room, as `between`.
    public static func run(_ count: Int, after lower: SortKey?, before upper: SortKey?) -> [SortKey] {
        guard count > 0 else { return [] }
        guard let middle = between(lower, upper) else { return [] }
        let below = (count - 1) / 2
        let first = run(below, after: lower, before: middle)
        let last = run(count - 1 - below, after: middle, before: upper)
        guard first.count == below, last.count == count - 1 - below else { return [] }
        return first + [middle] + last
    }

    /// David Greenspan's midpoint for fractional indexing: a string strictly between `lower` and `upper` (`nil` is past every
    /// key), where `lower` < `upper` and neither ends in the lowest digit. `lower` empty is before every key.
    private static func midpoint(_ lower: [UInt8], _ upper: [UInt8]?) -> [UInt8] {
        if let upper {
            // The prefix the two share, then what lies between the rest.
            var shared = 0
            while shared < upper.count, (shared < lower.count ? lower[shared] : zero) == upper[shared] { shared += 1 }
            if shared > 0 {
                let rest = midpoint(Array(lower.dropFirst(shared)), Array(upper.dropFirst(shared)))
                return Array(upper[..<shared]) + rest
            }
        }
        let low = lower.first.flatMap { digits.firstIndex(of: $0) } ?? 0
        let high = upper.flatMap { $0.first }.flatMap { digits.firstIndex(of: $0) } ?? digits.count
        if high - low > 1 {
            return [digits[(low + high + 1) / 2]]
        }
        // Next to each other: a shorter key than `upper` if there is one, else one more digit after `lower`'s first.
        if let upper, upper.count > 1 { return [upper[0]] }
        return [digits[low]] + midpoint(Array(lower.dropFirst()), nil)
    }

    public init(from decoder: any Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let key = SortKey(rawValue: text) else {
            let context = DecodingError.Context(
                codingPath: decoder.codingPath, debugDescription: "not a sort key: \(text)"
            )
            throw DecodingError.dataCorrupted(context)
        }
        self = key
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}
