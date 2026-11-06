import Foundation
import HostLink
import TerminalBackend

/// Why a herdr call failed.
public enum HerdrError: Error, Hashable, Sendable {
    /// The server answered with an error record.
    case server(code: String, message: String)
    /// Bytes that are not what the protocol promises.
    case malformed(String)
    /// A single record went past its bound.
    case responseTooLarge(limit: Int)
    /// The connection ended without an answer. `detail` holds any standard error from a bridge.
    case connectionClosed(detail: String)
    case timedOut(String)
    /// The transport below failed.
    case link(HostLinkError)
    /// This server's version cannot do what was asked.
    case unsupported(String)
    /// The endpoint cannot be used as given, such as a relative socket path.
    case invalidEndpoint(String)
    case cancelled

    /// `Error` as this type. Cancellation of any kind becomes `.cancelled`.
    public static func from(_ error: any Error) -> HerdrError {
        switch error {
        case let error as HerdrError: error
        case is CancellationError: .cancelled
        case HostLinkError.cancelled: .cancelled
        case let error as HostLinkError: .link(error)
        default: .malformed("\(error)")
        }
    }
}

/// Runs `body`, and gives up with `.timedOut` after `limit`. `body` must react to cancellation.
func withHerdrDeadline<Value: Sendable>(
    _ limit: Duration, label: String, _ body: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    try await withThrowingTaskGroup(of: Value.self) { group in
        group.addTask(operation: body)
        group.addTask {
            try await Task.sleep(for: limit)
            throw HerdrError.timedOut("\(label) did not finish in \(limit)")
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else { throw HerdrError.cancelled }
        return first
    }
}

extension HerdrError: BackendErrorDescribing {
    public var serverMessage: String? {
        if case .server(_, let message) = self { return message }
        return nil
    }

    public var isTimeout: Bool {
        if case .timedOut = self { return true }
        return false
    }
}
