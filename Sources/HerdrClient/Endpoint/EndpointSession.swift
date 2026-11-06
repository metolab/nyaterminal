import Foundation
import HostLink

/// Reads `[u32 LE length][payload]` frames off a byte stream. Holds at most one frame and what came with its end.
struct EndpointFrameReader {
    private let stream: any ByteStream
    private var buffer: [UInt8] = []
    /// Where the next frame starts. What is before it is dropped now and then, not after every frame.
    private var start = 0

    init(stream: any ByteStream) {
        self.stream = stream
    }

    /// The next payload, or `nil` at a clean end of stream. A frame past `EndpointFraming.maxFrameBytes` cannot be skipped
    /// without reading it, and nothing herdr sends is that large, so it ends the connection.
    mutating func next() async throws -> Data? {
        while true {
            if buffer.count - start >= 4 {
                let length = (0..<4).reduce(0) { $0 | Int(buffer[start + $1]) << (8 * $1) }
                guard length <= EndpointFraming.maxFrameBytes else {
                    throw HerdrError.responseTooLarge(limit: EndpointFraming.maxFrameBytes)
                }
                if buffer.count - start >= 4 + length {
                    let payload = Data(buffer[(start + 4)..<(start + 4 + length)])
                    start += 4 + length
                    return payload
                }
            }
            if start > 0 {
                buffer.removeFirst(start)
                start = 0
            }
            guard let chunk = try await stream.read() else {
                if buffer.isEmpty { return nil }
                throw HerdrError.connectionClosed(detail: "the endpoint ended inside a frame")
            }
            buffer.append(contentsOf: chunk)
        }
    }
}

/// The part of `shell.snapshot.v1` a viewer needs: what requests carry, and which tab the client shows.
struct EndpointSnapshotHead: Decodable, Sendable {
    let bootID: String
    let focusedTabID: String?

    enum CodingKeys: String, CodingKey {
        case bootID = "boot_id"
        case focusedTabID = "focused_tab_id"
    }
}

/// One connection to herdr's client socket: the handshake, then messages both ways, requests answered over it, and a heartbeat.
/// `run` reads until the connection ends; everything that is not an answer goes to its `deliver`.
actor EndpointSession {
    /// What the server said it is and can do.
    struct Welcome: Sendable {
        let serverVersion: String
        let capabilities: Set<String>
        let methods: Set<String>
    }

    let welcome: Welcome
    private let stream: any ByteStream
    private var reader: EndpointFrameReader?
    private let writer: EndpointWriter
    private var bootID = ""
    private var pending: [String: PendingRequest] = [:]
    private var nextRequest: UInt64 = 0
    private var lastHeard = ContinuousClock.now
    private var isClosed = false
    /// Why requests can no longer be answered, once the connection ended.
    private var ended: (any Error)?

    private struct PendingRequest {
        var data = Data()
        let continuation: CheckedContinuation<Data, any Error>
    }

    /// herdr's own client pings every 5 s and gives up 10 s after the last word (`src/client/endpoint/health.rs`).
    static let heartbeatInterval: Duration = .seconds(5)
    static let heartbeatTimeout: Duration = .seconds(10)

    private init(stream: any ByteStream, reader: EndpointFrameReader, welcome: Welcome) {
        self.stream = stream
        self.reader = reader
        self.welcome = welcome
        writer = EndpointWriter(stream: stream)
    }

    /// Says hello and waits for the welcome, within `timeout`. Closes `stream` when it throws.
    static func open(stream: any ByteStream, hello: EndpointHello, timeout: Duration) async throws -> EndpointSession {
        do {
            return try await withHerdrDeadline(timeout, label: "the endpoint handshake") {
                try await stream.write(EndpointFraming.framed(try hello.message().payload()))
                var reader = EndpointFrameReader(stream: stream)
                while let payload = try await reader.next() {
                    guard case .control(let kind, let data) = try EndpointServerMessage.decode(payload),
                          kind == EndpointKinds.welcome else { continue }
                    let welcome = try JSONDecoder().decode(EndpointWelcome.self, from: Data(data.utf8))
                    if let error = welcome.error { throw HerdrError.server(code: error.code, message: error.message) }
                    guard welcome.generation == EndpointHello.generation else {
                        throw HerdrError.unsupported("endpoint generation \(welcome.generation)")
                    }
                    return EndpointSession(stream: stream, reader: reader, welcome: Welcome(
                        serverVersion: welcome.serverVersion, capabilities: Set(welcome.capabilities),
                        methods: Set(welcome.methods)
                    ))
                }
                throw HerdrError.connectionClosed(detail: await Self.stderrText(stream))
            }
        } catch {
            await stream.close()
            throw HerdrError.from(error)
        }
    }

    private static func stderrText(_ stream: any ByteStream) async -> String {
        String(bytes: await stream.stderrTail().suffix(400), encoding: .utf8) ?? ""
    }

    /// Reads until the connection ends, which it returns from, or fails, which it throws. Answers to requests are taken here; the
    /// rest go to `deliver`, in order, one at a time. Pings while it reads, if the server has a heartbeat.
    func run(deliver: @escaping @Sendable (EndpointServerMessage) async -> Void) async throws {
        guard var reader else { return }
        self.reader = nil
        let heartbeat = welcome.capabilities.contains(EndpointKinds.healthCapability) ? Task { await beat() } : nil
        defer { heartbeat?.cancel() }
        do {
            while let payload = try await reader.next() {
                lastHeard = .now
                let message = try EndpointServerMessage.decode(payload)
                if take(message) { continue }
                await deliver(message)
            }
            failPending(HerdrError.connectionClosed(detail: await Self.stderrText(stream)))
        } catch {
            let failure = HerdrError.from(error)
            failPending(failure)
            throw failure
        }
    }

    /// Whether `message` was for this session alone: an answer, a pong, or the boot id requests need.
    private func take(_ message: EndpointServerMessage) -> Bool {
        switch message {
        case .responseChunk(_, let id, let isFinal, let data):
            guard var request = pending[id] else { return true }
            request.data.append(data)
            if isFinal {
                pending[id] = nil
                request.continuation.resume(returning: request.data)
            } else {
                pending[id] = request
            }
            return true
        case .control(let kind, let data) where kind == EndpointKinds.snapshot:
            // Only what requests need, so that a field of a newer server's snapshot cannot cost the boot id.
            if let snapshot = try? JSONDecoder().decode(EndpointSnapshotHead.self, from: Data(data.utf8)) {
                bootID = snapshot.bootID
            }
            return false
        case .control(let kind, _) where kind == EndpointKinds.healthPong:
            return true
        default:
            return false
        }
    }

    private func beat() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: Self.heartbeatInterval)
            guard !Task.isCancelled, !isClosed else { return }
            if ContinuousClock.now - lastHeard > Self.heartbeatTimeout {
                // Nothing came back, not even a pong: the connection died without a word. Closing ends `run`.
                await close()
                return
            }
            try? await send(.control(kind: EndpointKinds.healthPing, data: ""))
        }
    }

    /// Sends one message. Returns once the transport took it.
    func send(_ message: EndpointClientMessage) async throws {
        try await writer.write(EndpointFraming.framed(message.payload()))
    }

    /// One endpoint operation through this client's lane, as herdr's own client sends it: `{"id","method","params"}`. Returns
    /// `result` as JSON, or throws the server's error. Needs the first snapshot, which carries the boot id.
    func request(_ method: String, params: [String: EndpointJSON]) async throws -> Data {
        nextRequest += 1
        let id = "nya-\(nextRequest)"
        let body = EndpointJSON.object([
            "id": .string(id), "method": .string(method), "params": .object(params)
        ])
        let message = EndpointClientMessage.request(bootID: bootID, json: body.text)
        let data = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, any Error>) in
            if let ended {
                continuation.resume(throwing: ended)
                return
            }
            pending[id] = PendingRequest(continuation: continuation)
            Task { await self.sendRequest(message, id: id) }
        }
        return try EndpointResponse.result(of: data)
    }

    private func sendRequest(_ message: EndpointClientMessage, id: String) async {
        do {
            try await send(message)
        } catch {
            pending.removeValue(forKey: id)?.continuation.resume(throwing: HerdrError.from(error))
        }
    }

    private func failPending(_ error: any Error) {
        if ended == nil { ended = error }
        let waiting = pending
        pending = [:]
        for request in waiting.values { request.continuation.resume(throwing: error) }
    }

    /// Says goodbye and closes the transport. Safe to repeat.
    func close() async {
        guard !isClosed else { return }
        isClosed = true
        try? await withHerdrDeadline(.seconds(1), label: "detaching") { [self] in try await send(.detach) }
        await stream.close()
        failPending(HerdrError.cancelled)
    }
}

/// One writer for a stream, so that frames never interleave however many tasks send.
actor EndpointWriter {
    private let stream: any ByteStream
    private var tail: Task<Void, any Error>?

    init(stream: any ByteStream) {
        self.stream = stream
    }

    func write(_ data: Data) async throws {
        let previous = tail
        let stream = stream
        let task = Task {
            _ = try? await previous?.value
            try await stream.write(data)
        }
        tail = task
        try await task.value
    }
}
