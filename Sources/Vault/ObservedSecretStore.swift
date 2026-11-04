import Foundation

/// A secrets store that says which accounts change through it, for the iCloud sync to follow what features write.
///
/// Writes that must not be reported, such as what iCloud itself brought in, go to `unobserved`, which is the same store underneath.
public struct ObservedSecretStore: SecretStore {
    public let unobserved: any SecretStore
    private let feed = SecretChangeFeed()

    public init(_ base: any SecretStore) {
        unobserved = base
    }

    public func read(account: String) async throws -> Data? {
        try await unobserved.read(account: account)
    }

    public func write(_ secret: Data, account: String) async throws {
        try await unobserved.write(secret, account: account)
        await feed.publish(account)
    }

    public func delete(account: String) async throws {
        try await unobserved.delete(account: account)
        await feed.publish(account)
    }

    public func accounts(withPrefix prefix: String) async throws -> [String] {
        try await unobserved.accounts(withPrefix: prefix)
    }

    /// The account of each write or delete from now on. A failed one is not reported.
    public func changes() async -> AsyncStream<String> {
        await feed.subscribe()
    }
}

private actor SecretChangeFeed {
    private var readers: [UUID: AsyncStream<String>.Continuation] = [:]

    func publish(_ account: String) {
        for reader in readers.values { reader.yield(account) }
    }

    func subscribe() -> AsyncStream<String> {
        let (stream, continuation) = AsyncStream.makeStream(of: String.self)
        let key = UUID()
        readers[key] = continuation
        continuation.onTermination = { _ in Task { await self.remove(key) } }
        return stream
    }

    private func remove(_ key: UUID) {
        readers[key] = nil
    }
}
