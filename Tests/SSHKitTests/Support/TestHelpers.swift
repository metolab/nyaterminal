import CryptoKit
import Foundation
import SSHHostLink
import SSHKit
import Testing

/// Fails instead of hanging. Hangs are the failure mode of everything tested here.
func withTimeout<Value: Sendable>(
    _ duration: Duration = .seconds(60),
    _ what: String = "operation",
    _ body: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    try await withThrowingTaskGroup(of: Value.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(for: duration)
            throw TestTimeout(what: what, duration: duration)
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else { throw TestTimeout(what: what, duration: duration) }
        return first
    }
}

struct TestTimeout: Error, CustomStringConvertible {
    let what: String
    let duration: Duration
    var description: String { "\(what) took longer than \(duration)" }
}

extension SSHChannel {
    func readAll() async throws -> Data {
        var collected = Data()
        while let chunk = try await read() { collected.append(chunk) }
        return collected
    }
}

extension SSHConnection {
    /// Runs a command to its end. Output, exit code, standard error.
    func capture(_ command: String) async throws -> (output: String, code: Int32?, stderr: String) {
        let channel = try await exec(command)
        let output = try await channel.readAll()
        let status = try await channel.exitStatus()
        let stderr = channel.stderrTail
        await channel.close()
        return (String(decoding: output, as: UTF8.self), status.code, String(decoding: stderr, as: UTF8.self))
    }
}

/// Reproducible bytes, so integrity checks do not need to keep what was sent.
struct PatternBytes {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed &* 0x9E37_79B9_7F4A_7C15 | 1
    }

    mutating func next(_ count: Int) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { raw in
            let words = raw.bindMemory(to: UInt64.self)
            for index in words.indices {
                state ^= state << 13
                state ^= state >> 7
                state ^= state << 17
                words[index] = state
            }
            for index in (words.count * 8)..<count {
                state ^= state << 13
                state ^= state >> 7
                state ^= state << 17
                raw[index] = UInt8(truncatingIfNeeded: state)
            }
        }
        return data
    }
}

func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func sshError(_ body: () async throws -> Void) async -> SSHError? {
    do {
        try await body()
        return nil
    } catch let error as SSHError {
        return error
    } catch {
        Issue.record("not an SSHError: \(error)")
        return nil
    }
}

/// Waits for a condition that becomes true on its own time.
func eventually(
    _ timeout: Duration = .seconds(10),
    _ condition: @escaping @Sendable () async -> Bool
) async -> Bool {
    let clock = ContinuousClock()
    let end = clock.now + timeout
    while clock.now < end {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await condition()
}

extension SSHHostLinkOptions {
    /// The product refuses an unknown host key unless a person accepts it. A test against a fixture with a fresh key opts in to
    /// trusting it the first time.
    static var trustingFirstUse: SSHHostLinkOptions {
        var options = SSHHostLinkOptions()
        options.hostKeyPolicy = .trustOnFirstUse
        return options
    }
}
