import Foundation

// herdr's endpoint protocol, generation 1, as bincode: `ClientMessage` and `ServerMessage` in `src/protocol/wire.rs`
// at v0.9.5. Both enums are frozen for the generation, so their variant indexes below are the protocol; new behaviour
// arrives as named `EndpointControl` messages instead. Only the variants this client uses are here.

/// What this client sends, herdr's `ClientMessage`. Only the variants it uses.
enum EndpointClientMessage: Sendable, Equatable {
    /// `EndpointControl`, a named JSON message. The hello goes this way.
    case control(kind: String, data: String)
    /// `ClientShellResize`, without pixel mouse geometry.
    case resize(cols: UInt16, rows: UInt16, cellWidth: UInt32, cellHeight: UInt32)
    /// `ClientShellPaneInput`: input for one pane, already classified by this client.
    case paneInput(paneID: String, events: [EndpointInputEvent])
    /// `ClientShellEndpointRequest`: one API request as JSON, answered by `responseChunk`s.
    case request(bootID: String, json: String)
    /// `ClientShellHostTheme`: what colours the terminal around the panes has.
    case hostTheme(EndpointThemeUpdate)
    /// `ClientShellFocus`
    case focus(Bool)
    /// `Detach`: a clean goodbye.
    case detach

    /// `ClientMessage` variant indexes.
    enum Tag {
        static let detach: UInt32 = 4
        static let resize: UInt32 = 12
        static let paneInput: UInt32 = 13
        static let request: UInt32 = 15
        static let hostTheme: UInt32 = 17
        static let focus: UInt32 = 18
        static let control: UInt32 = 20
    }

    /// The bincode payload, without the length prefix.
    func payload() -> Data {
        var writer = BincodeWriter()
        switch self {
        case let .control(kind, data):
            writer.variant(Tag.control)
            writer.string(kind)
            writer.string(data)
        case let .resize(cols, rows, cellWidth, cellHeight):
            writer.variant(Tag.resize)
            writer.u32(cellWidth)
            writer.u32(cellHeight)
            writer.u16(cols)
            writer.u16(rows)
            writer.bool(false)
        case let .paneInput(paneID, events):
            writer.variant(Tag.paneInput)
            writer.string(paneID)
            writer.sequence(events) { writer, event in event.write(to: &writer) }
        case let .request(bootID, json):
            writer.variant(Tag.request)
            writer.string(bootID)
            writer.string(json)
        case let .hostTheme(update):
            writer.variant(Tag.hostTheme)
            update.write(to: &writer)
        case let .focus(focused):
            writer.variant(Tag.focus)
            writer.bool(focused)
        case .detach:
            writer.variant(Tag.detach)
        }
        return writer.data
    }
}

/// What the server sends, herdr's `ServerMessage`. Every variant's tag is known; the ones this client uses are decoded
/// whole, and must use their whole payload.
enum EndpointServerMessage: Sendable, Equatable {
    /// `ServerShutdown`
    case shutdown(reason: String?)
    /// `Clipboard`: OSC 52 from a pane.
    case clipboard(base64: String)
    /// `TerminalBell`
    case bell(count: UInt16)
    /// `PaneSurface`: the whole surface, replacing what was drawn.
    case surface(EndpointSurfaceFrame)
    /// `PaneSurfacePatch`: changes to the last surface.
    case patch(EndpointSurfacePatch)
    /// `ClientShellEndpointResponseChunk`: part of a response, in order; the JSON is complete after the final one.
    case responseChunk(bootID: String, requestID: String, isFinal: Bool, data: Data)
    /// `EndpointControl`: welcome, snapshot, health pong, agent completions and whatever is named later.
    case control(kind: String, data: String)
    /// `ClientShellError`
    case shellError(String)
    /// `WindowTitle`. `nil` restores the default.
    case windowTitle(String?)
    /// A known variant this client does not read (`Welcome`, `Terminal`, `Graphics`, `Notify`, `MouseCapture`, ...).
    /// Its payload is not decoded.
    case ignored(tag: UInt32)

    /// `ServerMessage` variant indexes.
    enum Tag {
        static let shutdown: UInt32 = 3
        static let clipboard: UInt32 = 5
        static let windowTitle: UInt32 = 6
        static let bell: UInt32 = 9
        static let surface: UInt32 = 13
        static let shellError: UInt32 = 15
        static let responseChunk: UInt32 = 18
        static let patch: UInt32 = 19
        static let control: UInt32 = 20
        /// `EndpointControl` is the last variant; anything after it is not generation 1.
        static let last: UInt32 = 20
    }

    /// Decodes one payload, without its length prefix. Throws `BincodeError` for an unknown tag, a misread, or
    /// trailing bytes after a decoded variant.
    static func decode(_ payload: Data) throws -> EndpointServerMessage {
        var reader = BincodeReader(payload)
        let tag = try reader.variant()
        guard let decode = decoders[tag] else {
            guard tag <= Tag.last else { throw BincodeError.invalid("unknown server message \(tag)") }
            return .ignored(tag: tag)
        }
        let message = try decode(&reader)
        try reader.finish()
        return message
    }

    private typealias Decoder = @Sendable (inout BincodeReader) throws -> EndpointServerMessage

    private static let decoders: [UInt32: Decoder] = [
        Tag.shutdown: { reader in .shutdown(reason: try reader.option { try $0.string() }) },
        Tag.clipboard: { reader in .clipboard(base64: try reader.string()) },
        Tag.windowTitle: { reader in .windowTitle(try reader.option { try $0.string() }) },
        Tag.bell: { reader in .bell(count: try reader.u16()) },
        Tag.surface: { reader in .surface(try EndpointSurfaceFrame(from: &reader)) },
        Tag.shellError: { reader in .shellError(try reader.string()) },
        Tag.responseChunk: { reader in
            .responseChunk(
                bootID: try reader.string(), requestID: try reader.string(), isFinal: try reader.bool(),
                data: try reader.bytes()
            )
        },
        Tag.patch: { reader in .patch(try EndpointSurfacePatch(from: &reader)) },
        Tag.control: { reader in .control(kind: try reader.string(), data: try reader.string()) }
    ]
}

/// herdr's frames: a `u32` little-endian length, then that many bytes of payload.
enum EndpointFraming {
    /// herdr's `MAX_FRAME_SIZE`, 2 MiB. herdr refuses a longer frame from a client; a server only sends one longer
    /// when Kitty graphics are on (`MAX_GRAPHICS_FRAME_SIZE`, 32 MiB), which this client does not ask for.
    static let maxFrameBytes = 2 * 1024 * 1024
    static let prefixBytes = 4

    static func framed(_ payload: Data) -> Data {
        let length = UInt32(truncatingIfNeeded: payload.count)
        var frame = Data(capacity: prefixBytes + payload.count)
        for index in 0..<prefixBytes { frame.append(UInt8(truncatingIfNeeded: length >> (8 * index))) }
        frame.append(payload)
        return frame
    }

    /// The payload length a prefix announces. `prefix` must hold at least four bytes.
    static func payloadLength(prefix: Data) -> Int? {
        guard prefix.count >= prefixBytes else { return nil }
        var length = 0
        for (index, byte) in prefix.prefix(prefixBytes).enumerated() { length |= Int(byte) << (8 * index) }
        return length
    }
}
