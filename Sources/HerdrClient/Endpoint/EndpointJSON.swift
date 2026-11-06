import Foundation

/// A JSON value for the parameters of an endpoint request, which are few and small.
enum EndpointJSON: Sendable, Hashable {
    case string(String)
    case int(Int)
    case bool(Bool)
    case object([String: EndpointJSON])
    case null

    /// Compact JSON text, keys sorted so that it is the same each time.
    var text: String {
        switch self {
        case .string(let value):
            let data = (try? JSONEncoder().encode(value)) ?? Data()
            return String(bytes: data, encoding: .utf8) ?? #""""#
        case .int(let value):
            return String(value)
        case .bool(let value):
            return value ? "true" : "false"
        case .null:
            return "null"
        case .object(let members):
            let pairs = members.sorted { $0.key < $1.key }
                .map { EndpointJSON.string($0.key).text + ":" + $0.value.text }
            return "{" + pairs.joined(separator: ",") + "}"
        }
    }
}
