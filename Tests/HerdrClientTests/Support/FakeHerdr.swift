import Domain
import Foundation
import HostLink

func fixture(_ name: String) throws -> Data {
    guard let url = Bundle.module.url(forResource: "Fixtures/herdr/\(name)", withExtension: nil) else {
        throw HostLinkError.protocolFailure("no fixture \(name)")
    }
    return try Data(contentsOf: url)
}

func fixtureLines(_ name: String) throws -> [Data] {
    try fixture(name).split(separator: UInt8(ascii: "\n")).map { Data($0) }
}

/// A stream the fake server answers on. Reads honor cancellation, like the real ones.
actor FakeStream: ByteStream {
    private var chunks: [Data] = []
    private var ended = false
    private var failure: HostLinkError?
    private var waiter: (id: UUID, continuation: CheckedContinuation<Data?, any Error>)?
    private var pendingLine = Data()
    private(set) var writtenLines: [String] = []
    private let server: FakeHerdr?
    let id = UUID()
    private(set) var isClosed = false
    let exitCode: Int32?
    let stderr: Data

    init(server: FakeHerdr?, exitCode: Int32? = nil, stderr: Data = Data()) {
        self.server = server
        self.exitCode = exitCode
        self.stderr = stderr
    }

    func feed(_ data: Data) {
        guard !ended, !isClosed else { return }
        if let waiter {
            self.waiter = nil
            waiter.continuation.resume(returning: data)
        } else {
            chunks.append(data)
        }
    }

    func finish(failure: HostLinkError? = nil) {
        guard !ended else { return }
        ended = true
        self.failure = failure
        if let waiter {
            self.waiter = nil
            if let failure { waiter.continuation.resume(throwing: failure) } else { waiter.continuation.resume(returning: nil) }
        }
    }

    func read() async throws -> Data? {
        if !chunks.isEmpty { return chunks.removeFirst() }
        if isClosed { throw HostLinkError.closed }
        if ended {
            if let failure { throw failure }
            return nil
        }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: HostLinkError.cancelled)
                } else {
                    waiter = (id, continuation)
                }
            }
        } onCancel: {
            Task { await self.cancelRead(id) }
        }
    }

    private func cancelRead(_ id: UUID) {
        guard let waiter, waiter.id == id else { return }
        self.waiter = nil
        waiter.continuation.resume(throwing: HostLinkError.cancelled)
    }

    func write(_ data: Data) async throws {
        if isClosed { throw HostLinkError.closed }
        if ended { throw failure ?? HostLinkError.closed }
        pendingLine.append(data)
        while let newline = pendingLine.firstIndex(of: UInt8(ascii: "\n")) {
            let line = Data(pendingLine[pendingLine.startIndex..<newline])
            pendingLine = Data(pendingLine[(newline + 1)...])
            writtenLines.append(String(decoding: line, as: UTF8.self))
            await server?.handle(line: line, on: self)
        }
    }

    func closeWrite() async throws {}

    func close() async {
        guard !isClosed else { return }
        isClosed = true
        if let waiter {
            self.waiter = nil
            waiter.continuation.resume(throwing: HostLinkError.closed)
        }
        await server?.closed(self)
    }

    func exitStatus() async throws -> RemoteExitStatus? {
        exitCode.map { RemoteExitStatus(code: $0) }
    }

    func stderrTail() async -> Data { stderr }
}

/// One request as the server got it.
struct FakeRequest: Sendable {
    let method: String
    let params: [String: FakeJSON]
}

/// Just enough JSON to look at what was sent.
indirect enum FakeJSON: Sendable, Hashable {
    case string(String), number(Double), bool(Bool), array([FakeJSON]), object([String: FakeJSON]), null

    init(_ value: Any) {
        switch value {
        case let value as String: self = .string(value)
        case let value as NSNumber:
            self = CFGetTypeID(value) == CFBooleanGetTypeID() ? .bool(value.boolValue) : .number(value.doubleValue)
        case let value as [Any]: self = .array(value.map(FakeJSON.init))
        case let value as [String: Any]: self = .object(value.mapValues(FakeJSON.init))
        default: self = .null
        }
    }

    var string: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var array: [FakeJSON] {
        if case .array(let value) = self { return value }
        return []
    }

    subscript(key: String) -> FakeJSON? {
        if case .object(let value) = self { return value[key] }
        return nil
    }
}

/// How the fake answers a method.
enum FakeReply: Sendable {
    /// The `result` value, as JSON text.
    case result(String)
    case error(code: String, message: String)
    /// These bytes, whatever they are.
    case raw(Data)
    /// Nothing, ever.
    case hang
    /// Ends the connection with no reply.
    case closeSilently
}

/// A herdr server in memory, behind a `HostLink`. Starts out healthy: the recorded fixtures answer.
actor FakeHerdr {
    var replies: [String: FakeReply] = [:]
    /// Consumed before `replies`, so a test can fail once and then work.
    var queuedReplies: [String: [FakeReply]] = [:]
    var snapshotResult: String
    var pingVersion = "0.9.0"
    /// What opening any stream throws, as if the whole connection failed.
    var linkFailure: HostLinkError?
    var socketFailure: HostLinkError?
    /// An exec whose command line contains this never answers.
    var hangExecs: String?
    /// What an exec whose command line contains the key writes before it ends.
    var execOutputs: [String: String] = [:]
    var locateOutput = """
    home=/home/fake
    config=/home/fake/.config/herdr
    socket=/home/fake/.config/herdr/sessions/nyatest/herdr.sock
    socket_exists=1
    herdr=/home/fake/.local/bin/herdr
    version=herdr 0.9.0

    """
    var hangLocate = false
    var bridgeSupported = false
    private(set) var requests: [FakeRequest] = []
    private(set) var execs: [String] = []
    private(set) var socketsOpened: [String] = []
    private(set) var openCount = 0
    private(set) var peakOpen = 0
    private var open: [UUID: FakeStream] = [:]
    private var execCommands: [UUID: String] = [:]
    private var subscribers: [UUID: (stream: FakeStream, panes: Set<String>)] = [:]
    private(set) var connectAttempts = 0

    init() throws {
        let envelope = try JSONSerialization.jsonObject(with: fixture("session.snapshot.json")) as? [String: Any]
        let result = envelope?["result"] ?? [:]
        snapshotResult = String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self)
    }

    func set(_ change: @Sendable (isolated FakeHerdr) -> Void) { change(self) }

    /// Lifecycle subscribers now.
    var lifecycleSubscribers: Int { subscribers.values.filter { $0.panes.isEmpty }.count }
    var paneSubscriptions: [Set<String>] { subscribers.values.filter { !$0.panes.isEmpty }.map(\.panes) }
    var openStreams: Int { open.count }

    func methods() -> [String] { requests.map(\.method) }

    func count(of method: String) -> Int { requests.filter { $0.method == method }.count }

    func requests(for method: String) -> [FakeRequest] { requests.filter { $0.method == method } }

    /// Sends a raw line to every lifecycle subscriber.
    func push(_ line: Data) async {
        for subscriber in subscribers.values where subscriber.panes.isEmpty {
            await subscriber.stream.feed(line + Data("\n".utf8))
        }
    }

    func push(_ text: String) async { await push(Data(text.utf8)) }

    /// Sends a raw line to pane-scoped subscribers.
    func pushToPaneSubscribers(_ text: String) async {
        for subscriber in subscribers.values where !subscriber.panes.isEmpty {
            await subscriber.stream.feed(Data((text + "\n").utf8))
        }
    }

    /// Every open stream dies, as when the connection drops.
    func killConnection(_ error: HostLinkError = .disconnected("connection lost")) async {
        let streams = Array(open.values)
        open = [:]
        subscribers = [:]
        for stream in streams { await stream.finish(failure: error) }
    }

    /// Server stop: subscribers see end of file, with no last record.
    func stopServer() async {
        let streams = Array(open.values)
        open = [:]
        subscribers = [:]
        for stream in streams { await stream.finish() }
    }

    fileprivate func openedSocket(_ path: String) throws -> FakeStream {
        connectAttempts += 1
        if let linkFailure { throw linkFailure }
        if let socketFailure { throw socketFailure }
        socketsOpened.append(path)
        return register(FakeStream(server: self))
    }

    private func register(_ stream: FakeStream) -> FakeStream {
        open[stream.id] = stream
        openCount += 1
        peakOpen = max(peakOpen, open.count)
        return stream
    }

    fileprivate func openedExec(_ command: String) async throws -> FakeStream {
        connectAttempts += 1
        if let linkFailure { throw linkFailure }
        execs.append(command)
        if command.contains("remote-api-bridge"), command.contains("--check") {
            let stream = register(FakeStream(server: self, exitCode: bridgeSupported ? 0 : 2))
            if bridgeSupported { await stream.feed(Data("herdr-api-bridge-v1\n".utf8)) }
            await stream.finish()
            return stream
        }
        if command.contains("remote-api-bridge") { return register(FakeStream(server: self)) }
        let stream = register(FakeStream(server: self, exitCode: 0))
        execCommands[stream.id] = command
        if let hangExecs, command.contains(hangExecs) { return stream }
        if let output = execOutputs.first(where: { command.contains($0.key) })?.value {
            await stream.feed(Data(output.utf8))
        }
        if command.contains("herdr-locate") {
            if hangLocate { return stream }
            await stream.feed(Data(locateOutput.utf8))
        }
        await stream.finish()
        return stream
    }

    /// Exec streams still open whose command line contains `text`.
    func openStreamCount(containing text: String) -> Int {
        open.keys.filter { execCommands[$0]?.contains(text) == true }.count
    }

    fileprivate func closed(_ stream: FakeStream) {
        open[stream.id] = nil
        subscribers[stream.id] = nil
    }

    fileprivate func handle(line: Data, on stream: FakeStream) async {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let method = object["method"] as? String, let id = object["id"] as? String else {
            await stream.feed(Data(#"{"id":"","error":{"code":"invalid_request","message":"bad"}}"#.utf8) + Data("\n".utf8))
            return
        }
        let params = (object["params"] as? [String: Any] ?? [:]).mapValues(FakeJSON.init)
        requests.append(FakeRequest(method: method, params: params))
        await answer(method: method, id: id, params: params, on: stream)
    }

    private func answer(method: String, id: String, params: [String: FakeJSON], on stream: FakeStream) async {
        let reply: FakeReply
        if var queue = queuedReplies[method], !queue.isEmpty {
            reply = queue.removeFirst()
            queuedReplies[method] = queue
        } else {
            reply = replies[method] ?? defaultReply(method: method)
        }
        switch reply {
        case .result(let json):
            if method == "events.subscribe" { register(subscriber: stream, params: params) }
            await stream.feed(Data(#"{"id":"\#(id)","result":\#(json)}"#.utf8) + Data("\n".utf8))
            if method != "events.subscribe" { await finish(stream) }
        case .error(let code, let message):
            await stream.feed(Data(#"{"id":"\#(id)","error":{"code":"\#(code)","message":"\#(message)"}}"#.utf8) + Data("\n".utf8))
            await finish(stream)
        case .raw(let data):
            await stream.feed(data)
        case .hang:
            break
        case .closeSilently:
            await finish(stream)
        }
    }

    private func finish(_ stream: FakeStream) async {
        await stream.finish()
    }

    private func register(subscriber stream: FakeStream, params: [String: FakeJSON]) {
        let panes = (params["subscriptions"]?.array ?? []).compactMap { $0["pane_id"]?.string }
        subscribers[stream.id] = (stream, Set(panes))
    }

    private func defaultReply(method: String) -> FakeReply {
        switch method {
        case "ping": .result(#"{"type":"pong","version":"\#(pingVersion)","protocol":22,"capabilities":{"live_handoff":true,"endpoint_protocol_generation":1}}"#)
        case "session.snapshot": .result(snapshotResult)
        case "events.subscribe": .result(#"{"type":"subscription_started"}"#)
        default: .result(#"{"type":"ok"}"#)
        }
    }
}

/// `HostLink` over the fake server, so the code under test cannot tell the difference.
struct FakeLink: HostLink {
    let server: FakeHerdr

    func openSocket(_ path: RemotePath) async throws -> any ByteStream {
        try await server.openedSocket(path.value)
    }

    func exec(_ command: RemoteCommand) async throws -> any ByteStream {
        try await server.openedExec(command.commandLine)
    }

    func fileSystem() async throws -> any RemoteFileSystem {
        throw HostLinkError.protocolFailure("no files in the fake")
    }
}

/// Waits for a condition, polling, so that a bug fails the test instead of hanging it.
func eventually(
    within limit: Duration = .seconds(10), _ what: String = "condition", _ condition: @Sendable () async -> Bool
) async throws {
    let start = ContinuousClock.now
    while ContinuousClock.now - start < limit {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    throw HostLinkError.timedOut("timed out waiting for \(what)")
}
