import Darwin
import Foundation
import HostLink
import os

/// What a Local link needs to be told. The defaults are the account this app runs as.
public struct LocalHostLinkOptions: Sendable {
    /// `$HOME` for everything it starts, and what `~` means.
    public var home: String
    /// A herdr binary a person named, whose directory is searched first.
    public var herdrPath: String?
    /// Streams open at once. Beyond this, `.channelRefused`, as a machine's `MaxSessions` would.
    public var maximumStreams = 64
    /// The environment to take from, normally this process's own.
    public var inherited: [String: String]

    public init(
        home: String = LocalEnvironment.accountHome(), herdrPath: String? = nil,
        inherited: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.home = home
        self.herdrPath = herdrPath
        self.inherited = inherited
    }
}

/// Keeps count of a link's open streams, and can end them all.
final class StreamRegistry: Sendable {
    private struct State {
        var open: [UUID: @Sendable () async -> Void] = [:]
        var isClosed = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let limit: Int

    init(limit: Int) {
        self.limit = limit
    }

    func reserve() throws -> StreamRegistration {
        let id = UUID()
        try state.withLock { state in
            if state.isClosed { throw HostLinkError.closed }
            if state.open.count >= limit {
                throw HostLinkError.channelRefused("more than \(limit) streams are open on this Mac")
            }
            state.open[id] = {}
        }
        return StreamRegistration(id: id, registry: self)
    }

    /// False if `closeAll` ran while the stream was being made, which then has to close it itself: `closeAll` saw only its
    /// placeholder, and the stream would outlive the link.
    fileprivate func attach(_ id: UUID, close: @escaping @Sendable () async -> Void) -> Bool {
        state.withLock { state in
            guard !state.isClosed else {
                state.open[id] = nil
                return false
            }
            state.open[id] = close
            return true
        }
    }

    fileprivate func remove(_ id: UUID) {
        _ = state.withLock { $0.open.removeValue(forKey: id) }
    }

    func closeAll() async {
        let closers = state.withLock { state -> [@Sendable () async -> Void] in
            state.isClosed = true
            return Array(state.open.values)
        }
        await withTaskGroup(of: Void.self) { group in
            for closer in closers { group.addTask { await closer() } }
        }
    }

    var openCount: Int { state.withLock { $0.open.count } }
}

/// One stream's place in the registry.
final class StreamRegistration: Sendable {
    private let id: UUID
    private let registry: StreamRegistry

    fileprivate init(id: UUID, registry: StreamRegistry) {
        self.id = id
        self.registry = registry
    }

    /// See `StreamRegistry.attach`.
    func attach(close: @escaping @Sendable () async -> Void) -> Bool {
        registry.attach(id, close: close)
    }

    func end() {
        registry.remove(id)
    }
}

/// `HostLink` for the Mac this runs on: a Unix socket, a child process, and POSIX file calls.
///
/// Everything above the seam behaves as it does over SSH. In particular, an exec starts in the home directory with no terminal,
/// and a refused socket says `.channelRefused`.
public final class LocalHostLink: HostLink {
    private let options: LocalHostLinkOptions
    private let environment: [String: String]
    private let registry: StreamRegistry

    public init(options: LocalHostLinkOptions = LocalHostLinkOptions()) {
        self.options = options
        var extra: [String] = []
        if let path = options.herdrPath, path.hasPrefix("/") {
            extra.append((path as NSString).deletingLastPathComponent)
        }
        var environment = LocalEnvironment.make(
            home: options.home, extraDirectories: extra, inherited: options.inherited
        )
        if environment["SHELL"] == nil { environment["SHELL"] = LocalEnvironment.accountShell() }
        // The locator's last resort is a login shell, which is exactly what this link does not run. See `LocalEnvironment`.
        environment[Self.noLoginShellVariable] = "1"
        if let path = options.herdrPath { environment[Self.namedBinaryVariable] = path }
        self.environment = environment
        registry = StreamRegistry(limit: options.maximumStreams)
    }

    static let noLoginShellVariable = "NYA_LOCATE_NO_LOGIN_SHELL"
    static let namedBinaryVariable = "NYA_LOCATE_NAMED"

    public var home: RemotePath { RemotePath(options.home) }

    public func openSocket(_ path: RemotePath) async throws -> any ByteStream {
        let registration = try registry.reserve()
        do {
            let absolute = path.resolved(home: home)
            let descriptor = AsyncDescriptor(taking: try LocalSocket.connect(path: absolute.value))
            guard registration.attach(close: { descriptor.close() }) else {
                descriptor.close()
                throw HostLinkError.closed
            }
            return LocalSocketStream(descriptor: descriptor, registration: registration)
        } catch {
            registration.end()
            throw error
        }
    }

    public func exec(_ command: RemoteCommand) async throws -> any ByteStream {
        let registration = try registry.reserve()
        do {
            let (child, pipes) = try LocalSpawn.start(
                commandLine: command.commandLine, directory: options.home, environment: environment
            )
            let stream = LocalProcessStream(child: child, pipes: pipes, registration: registration)
            guard registration.attach(close: { [weak stream] in await stream?.close() }) else {
                await stream.close()
                throw HostLinkError.closed
            }
            return stream
        } catch {
            registration.end()
            throw error
        }
    }

    public func fileSystem() async throws -> any RemoteFileSystem {
        LocalFileSystem(home: home)
    }

    /// Ends everything open on this link. Later calls throw `.closed`.
    public func close() async {
        await registry.closeAll()
    }

    /// Streams open now.
    public var openStreamCount: Int { registry.openCount }
}
