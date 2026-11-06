import Foundation

// The JSON that rides in `EndpointControl` messages and response chunks: herdr's `src/protocol/endpoint.rs`, the
// `ClientShellSnapshot` in `src/protocol/wire.rs`, and `SuccessResponse`/`ErrorResponse` in
// `src/api/schema/response.rs`, at v0.9.5. herdr adds JSON fields freely within a generation, so everything read here
// ignores what it does not know.

/// `EndpointControl` kinds, from herdr's `endpoint.rs`.
enum EndpointKinds {
    static let hello = "endpoint.hello.v1"
    static let welcome = "endpoint.welcome.v1"
    static let snapshot = "shell.snapshot.v1"
    /// Answered by a pong that echoes the ping's data, from the connection's reader, without touching server state.
    static let healthPing = "endpoint.health.ping.v1"
    static let healthPong = "endpoint.health.pong.v1"
    static let agentView = "endpoint.agent-view.v1"
    /// `EndpointAgentCompletions` JSON.
    static let agentCompletions = "endpoint.agent-completions.v1"
    /// The data is a token, which comes back as `presentationReady` once the server has sent what precedes it.
    static let presentationSync = "endpoint.presentation.sync.v1"
    static let presentationReady = "endpoint.presentation.ready.v1"
    /// The capability that says the server answers `healthPing`.
    static let healthCapability = EndpointCapabilities.healthCheck
}

/// The codecs of generation 1. A hello must list all four.
enum EndpointCodecs {
    static let snapshot = "shell.snapshot.v1"
    static let surface = "shell.surface.v1"
    static let input = "shell.input.semantic.v1"
    static let blob = "shell.blob.v1"
}

/// What a welcome can advertise.
enum EndpointCapabilities {
    static let surfaceReuse = "surface_reuse"
    static let surfaceDelta = "surface_delta"
    static let surfaceScroll = "surface_scroll"
    static let surfaceInterest = "surface_interest"
    static let presentationEffectsFence = "presentation_effects_fence"
    static let healthCheck = "health_check"
    static let agentViewProjection = "agent_view_projection"
    static let agentCompletions = "agent_completions"
}

/// herdr's `EndpointClientHello`, the first message on a connection, sent as `EndpointControl` kind `hello`.
/// The optional surface encodings stay off: this client reads full surfaces and patches only.
struct EndpointHello: Codable, Sendable, Equatable {
    /// herdr's `ENDPOINT_PROTOCOL_GENERATION`.
    static let generation: UInt32 = 1

    var generation: UInt32 = Self.generation
    /// A cell's size in pixels, or 0 when unknown. herdr derives pixel geometry from it: graphics, pixel mouse.
    var cellWidthPx: UInt32 = 0
    var cellHeightPx: UInt32 = 0
    var surfaceSize = EndpointHelloSize(cols: 80, rows: 24)
    var pixelMouse = false
    var directGraphics = false
    var endpointKeybindings = false
    var mouseCapture = true
    /// Whether the server should draw surfaces for this client now. One that is not shown can connect without.
    var surfaceActive = true
    var surfaceReuse = false
    var surfaceDelta = false
    var surfaceScroll = false
    var snapshotCodecs = [EndpointCodecs.snapshot]
    var surfaceCodecs = [EndpointCodecs.surface]
    var inputCodecs = [EndpointCodecs.input]
    var blobCodecs = [EndpointCodecs.blob]

    enum CodingKeys: String, CodingKey {
        case generation
        case cellWidthPx = "cell_width_px"
        case cellHeightPx = "cell_height_px"
        case surfaceSize = "surface_size"
        case pixelMouse = "pixel_mouse"
        case directGraphics = "direct_graphics"
        case endpointKeybindings = "endpoint_keybindings"
        case mouseCapture = "mouse_capture"
        case surfaceActive = "surface_active"
        case surfaceReuse = "surface_reuse"
        case surfaceDelta = "surface_delta"
        case surfaceScroll = "surface_scroll"
        case snapshotCodecs = "snapshot_codecs"
        case surfaceCodecs = "surface_codecs"
        case inputCodecs = "input_codecs"
        case blobCodecs = "blob_codecs"
    }

    /// The hello as the message that carries it.
    func message() throws -> EndpointClientMessage {
        guard let json = String(bytes: try JSONEncoder().encode(self), encoding: .utf8) else {
            throw HerdrError.malformed("hello is not UTF-8")
        }
        return .control(kind: EndpointKinds.hello, data: json)
    }
}

/// herdr's `ClientSurfaceSize`: the surface a client asks for, in cells.
struct EndpointHelloSize: Codable, Sendable, Equatable {
    var cols: UInt16
    var rows: UInt16
}

/// herdr's `EndpointServerWelcome`, the answer to a hello. An `error` means the server refused the connection.
struct EndpointWelcome: Decodable, Sendable, Equatable {
    /// herdr's `EndpointHandshakeError`.
    struct Failure: Decodable, Sendable, Equatable {
        var code: String
        var message: String
    }

    var generation: UInt32
    var serverVersion: String
    var snapshotCodec: String
    var surfaceCodec: String
    var inputCodec: String
    var blobCodec: String
    /// API methods a `request` may call.
    var methods: [String]
    var capabilities: [String]
    var error: Failure?

    enum CodingKeys: String, CodingKey {
        case generation, methods, capabilities, error
        case serverVersion = "server_version"
        case snapshotCodec = "snapshot_codec"
        case surfaceCodec = "surface_codec"
        case inputCodec = "input_codec"
        case blobCodec = "blob_codec"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        generation = try container.decode(UInt32.self, forKey: .generation)
        serverVersion = try container.decode(String.self, forKey: .serverVersion)
        snapshotCodec = try container.decode(String.self, forKey: .snapshotCodec)
        surfaceCodec = try container.decode(String.self, forKey: .surfaceCodec)
        inputCodec = try container.decode(String.self, forKey: .inputCodec)
        blobCodec = try container.decode(String.self, forKey: .blobCodec)
        methods = try container.decodeIfPresent([String].self, forKey: .methods) ?? []
        capabilities = try container.decodeIfPresent([String].self, forKey: .capabilities) ?? []
        error = try container.decodeIfPresent(Failure.self, forKey: .error)
    }
}

/// herdr's `EndpointAgentCompletions`: for each agent's pane, a sequence number that grows each time it finishes.
struct EndpointAgentCompletions: Decodable, Sendable, Equatable {
    var bootID: String
    var revision: UInt64
    var completions: [String: UInt64]

    enum CodingKeys: String, CodingKey {
        case revision, completions
        case bootID = "boot_id"
    }
}

/// One response to a `request`, herdr's `SuccessResponse` (`{"id", "result"}`) or `ErrorResponse`
/// (`{"id", "error": {"code", "message"}}`). Its JSON is the bytes of all chunks for the request, in order.
struct EndpointResponse: Sendable, Equatable {
    var id: String
    /// The `result` object as JSON, for the caller to decode as the method's result. herdr tags it with `"type"`.
    var result: Data?
    var errorCode: String?
    var errorMessage: String?

    init(json: Data) throws {
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else {
            throw HerdrError.malformed("response is not a JSON object")
        }
        id = object["id"] as? String ?? ""
        if let error = object["error"] as? [String: Any] {
            result = nil
            errorCode = error["code"] as? String ?? ""
            errorMessage = error["message"] as? String ?? ""
        } else if let value = object["result"] {
            result = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])
            errorCode = nil
            errorMessage = nil
        } else {
            throw HerdrError.malformed("response has neither result nor error")
        }
    }

    /// The `result` of a response's JSON, or the server's error as `HerdrError.server`.
    static func result(of json: Data) throws -> Data {
        let response = try EndpointResponse(json: json)
        if let result = response.result { return result }
        throw HerdrError.server(code: response.errorCode ?? "", message: response.errorMessage ?? "")
    }
}
