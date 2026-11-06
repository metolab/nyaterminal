import Foundation
import HostLink

/// Short commands on a machine, with a bound.
public enum LinkCommand {
    /// Runs `command` and reads what it says, within `limit`, throwing `timedOut(description)` past it. A command that hangs must
    /// not hold a person's button for ever. The stream is closed whichever way it ends, which also ends a read that is waiting.
    public static func output(
        of command: RemoteCommand, on link: any HostLink, limit: Duration, label: String, maxBytes: Int = 64 * 1024,
        timedOut: @escaping @Sendable (String) -> any Error = { HostLinkError.timedOut($0) }
    ) async throws -> Data {
        let stream = try await link.exec(command)
        let started = ContinuousClock.now
        let description = "\(label) did not finish in \(limit)"
        do {
            let output = try await withThrowingTaskGroup(of: Data.self) { group in
                group.addTask { try await stream.readToEnd(limit: maxBytes) }
                group.addTask {
                    try await Task.sleep(for: limit)
                    await stream.close()
                    throw timedOut(description)
                }
                defer { group.cancelAll() }
                return try await group.next() ?? Data()
            }
            await stream.close()
            return output
        } catch {
            await stream.close()
            // Closing the stream at the bound can end the read first, with the stream's own error: it is still the bound.
            if ContinuousClock.now - started >= limit { throw timedOut(description) }
            throw error
        }
    }
}
