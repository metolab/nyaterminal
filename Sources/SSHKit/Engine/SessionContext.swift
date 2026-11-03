import CLibSSH2
import Darwin
import Foundation

/// State libssh2's C callbacks need. The session's `abstract` pointer points at it, unretained, and
/// the engine owns it for longer than the session exists. Touched only on the engine thread.
final class SessionContext {
    /// Total bytes received. If this changed during a pump, packets for other channels may be
    /// waiting in libssh2's queue, so another pump must run before sleeping.
    var receivedBytes: UInt64 = 0
    /// Uptime of the last byte from the peer, for dead peer detection. Uptime excludes sleep, so a
    /// Mac waking up gives the peer a full bound to answer.
    var lastReceived: UInt64 = 0
    var promptResponder: (@Sendable (SSHAuthPrompts) -> [String])?
    /// Everything libssh2 has sent and the socket has not taken yet.
    let outbound = OutboundBuffer()
}

/// Bytes on their way to the socket.
///
/// libssh2 must never see a partial send. With a packet half sent, every other sender gets EAGAIN
/// until the owner retries, and while a rekey is pending the owner's retry goes into the key exchange
/// first, whose own send then waits for that same packet: a deadlock. So the send callback always
/// takes whole packets, and the engine paces senders by this buffer's size.
final class OutboundBuffer {
    /// Above this, the engine stops starting new data writes.
    static let highWater = 256 * 1024
    private var storage: [UInt8] = []
    private var head = 0

    var count: Int { storage.count - head }
    var isEmpty: Bool { head == storage.count }
    var hasRoom: Bool { count < Self.highWater }

    func append(_ bytes: UnsafeRawBufferPointer) {
        storage.append(contentsOf: bytes)
    }

    /// Sends what the socket takes. Returns the byte count, or a negative errno.
    func flush(to fd: Int32) -> Int {
        guard !isEmpty else { return 0 }
        let sent = storage.withUnsafeBytes { raw in
            Darwin.send(fd, raw.baseAddress.map { $0 + head }, raw.count - head, 0)
        }
        if sent < 0 { return errno == EAGAIN || errno == EINTR ? 0 : -Int(errno) }
        head += sent
        if isEmpty {
            storage.removeAll(keepingCapacity: storage.capacity <= 4 * Self.highWater)
            head = 0
        } else if head >= Self.highWater {
            storage.removeFirst(head)
            head = 0
        }
        return sent
    }
}

private let sendCallback: @convention(c) (
    libssh2_socket_t, UnsafeRawPointer?, Int, Int32, UnsafeMutablePointer<UnsafeMutableRawPointer?>?
) -> Int = { _, buffer, length, _, abstract in
    guard let raw = abstract?.pointee else { return -Int(EBADF) }
    let context = Unmanaged<SessionContext>.fromOpaque(raw).takeUnretainedValue()
    context.outbound.append(UnsafeRawBufferPointer(start: buffer, count: length))
    return length
}

private let receiveCallback: @convention(c) (
    libssh2_socket_t, UnsafeMutableRawPointer?, Int, Int32, UnsafeMutablePointer<UnsafeMutableRawPointer?>?
) -> Int = { socket, buffer, length, flags, abstract in
    let got = recv(socket, buffer, length, flags)
    if got < 0 {
        // As in libssh2's own default: failures are a negative errno, and EINTR means try again.
        return errno == EINTR ? -Int(EAGAIN) : -Int(errno)
    }
    if got > 0, let raw = abstract?.pointee {
        let context = Unmanaged<SessionContext>.fromOpaque(raw).takeUnretainedValue()
        context.receivedBytes &+= UInt64(got)
        context.lastReceived = DispatchTime.now().uptimeNanoseconds
    }
    return got
}

/// Answers keyboard-interactive prompts. libssh2 frees each answer with its allocator, which is
/// libc's because the session is created without custom ones.
let keyboardInteractiveCallback: @convention(c) (
    UnsafePointer<CChar>?, Int32, UnsafePointer<CChar>?, Int32, Int32,
    UnsafePointer<LIBSSH2_USERAUTH_KBDINT_PROMPT>?, UnsafeMutablePointer<LIBSSH2_USERAUTH_KBDINT_RESPONSE>?,
    UnsafeMutablePointer<UnsafeMutableRawPointer?>?
) -> Void = { name, nameLength, instruction, instructionLength, promptCount, prompts, responses, abstract in
    guard let raw = abstract?.pointee, let responses else { return }
    let context = Unmanaged<SessionContext>.fromOpaque(raw).takeUnretainedValue()
    guard let responder = context.promptResponder else { return }
    let count = Int(promptCount)
    let texts = (0..<count).map { index -> String in
        guard let prompt = prompts?[index], let text = prompt.text else { return "" }
        return lossyText(UnsafeRawBufferPointer(start: text, count: prompt.length))
    }
    let answers = responder(SSHAuthPrompts(
        name: decodeText(name, nameLength), instruction: decodeText(instruction, instructionLength), prompts: texts
    ))
    for index in 0..<count {
        let answer = index < answers.count ? answers[index] : ""
        responses[index].text = strdup(answer)
        responses[index].length = UInt32(answer.utf8.count)
    }
}

private func decodeText(_ pointer: UnsafePointer<CChar>?, _ length: Int32) -> String {
    guard let pointer, length > 0 else { return "" }
    return lossyText(UnsafeRawBufferPointer(start: pointer, count: Int(length)))
}

private func lossyText(_ raw: UnsafeRawBufferPointer) -> String {
    let bytes = Array(raw)
    return String(bytes: bytes, encoding: .utf8) ?? String(bytes: bytes, encoding: .isoLatin1) ?? ""
}

extension ConnectionEngine {
    /// Creates the session in non-blocking mode with the explicit algorithm lists.
    func createSession() throws {
        let abstract = Unmanaged.passUnretained(context).toOpaque()
        guard let session = libssh2_session_init_ex(nil, nil, nil, abstract) else {
            throw SSHError.protocolFailure(code: -6, "cannot allocate an SSH session")
        }
        self.session = session
        libssh2_session_set_blocking(session, 0)
        libssh2_session_callback_set2(
            session, LIBSSH2_CALLBACK_RECV, unsafeBitCast(receiveCallback, to: (@convention(c) () -> Void).self)
        )
        libssh2_session_callback_set2(
            session, LIBSSH2_CALLBACK_SEND, unsafeBitCast(sendCallback, to: (@convention(c) () -> Void).self)
        )
        libssh2_session_flag(session, LIBSSH2_FLAG_COMPRESS, configuration.compression ? 1 : 0)
        let algorithms = configuration.algorithms
        try setPreference(LIBSSH2_METHOD_KEX, algorithms.keyExchange)
        try setPreference(LIBSSH2_METHOD_HOSTKEY, algorithms.hostKey)
        for method in [LIBSSH2_METHOD_CRYPT_CS, LIBSSH2_METHOD_CRYPT_SC] {
            try setPreference(method, algorithms.cipher)
        }
        for method in [LIBSSH2_METHOD_MAC_CS, LIBSSH2_METHOD_MAC_SC] {
            try setPreference(method, algorithms.mac)
        }
        try setPreference(LIBSSH2_METHOD_SIGN_ALGO, algorithms.signature)
    }

    private func setPreference(_ method: Int32, _ list: String) throws {
        let code = libssh2_session_method_pref(session, method, list)
        if code != 0 { throw SSHError.protocolFailure(code: code, "bad algorithm list: \(list)") }
    }

    /// The session's most recent error: its code and libssh2's message.
    func lastError() -> (code: Int32, message: String) {
        var message: UnsafeMutablePointer<CChar>?
        var length: Int32 = 0
        let code = libssh2_session_last_error(session, &message, &length, 0)
        return (code, message.map { String(cString: $0) } ?? "")
    }

    /// Turns a negative libssh2 code into an error, marking the connection dead if it cannot go on.
    func failure(_ code: Int32, context label: String) -> SSHError {
        let message = lastError().message
        let error = SSHErrorMapping.error(code: code, message: message, context: label)
        if case .authenticationFailed = error, peerIsGone() {
            // libssh2 reports a connection lost while waiting for the answer as a failed login. A
            // caller must retry a network failure, and must not ask the user for new credentials.
            let lost = SSHError.disconnected(.peerClosed, "\(label): the connection was lost")
            noteFatal(lost)
            return lost
        }
        if !SSHErrorMapping.isConnectionUsable(after: code) { noteFatal(error) }
        return error
    }

    /// Looks at the socket without taking anything from it. True if the peer closed or it failed.
    private func peerIsGone() -> Bool {
        var byte: UInt8 = 0
        let got = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
        return got == 0 || (got < 0 && errno != EAGAIN && errno != EINTR)
    }

    /// Sends what the socket takes. True if bytes moved.
    @discardableResult
    func flushOutbound() -> Bool {
        let sent = context.outbound.flush(to: fd)
        if sent < 0 { noteFatal(.disconnected(.peerClosed, "sending: \(posixMessage(Int32(-sent)))")) }
        return sent > 0
    }

    /// Reads a status from a libssh2 call: `true` if finished, `false` if it must be retried.
    func finished(_ code: Int32, context label: String) throws -> Bool {
        if code == LIBSSH2_ERROR_EAGAIN {
            return false
        }
        if code < 0 { throw failure(code, context: label) }
        return true
    }

    /// Checks a null return from a libssh2 call that opens something. Throws unless it would block.
    func noteNullResult(context label: String) throws {
        let code = libssh2_session_last_errno(session)
        if code == LIBSSH2_ERROR_EAGAIN {
            return
        }
        throw failure(code, context: label)
    }

    func negotiatedAlgorithms() -> SSHNegotiatedAlgorithms {
        func method(_ type: Int32) -> String {
            libssh2_session_methods(session, type).map { String(cString: $0) } ?? "unknown"
        }
        return SSHNegotiatedAlgorithms(
            keyExchange: method(LIBSSH2_METHOD_KEX),
            hostKey: method(LIBSSH2_METHOD_HOSTKEY),
            cipherClientToServer: method(LIBSSH2_METHOD_CRYPT_CS),
            cipherServerToClient: method(LIBSSH2_METHOD_CRYPT_SC),
            macClientToServer: method(LIBSSH2_METHOD_MAC_CS),
            macServerToClient: method(LIBSSH2_METHOD_MAC_SC),
            compressionClientToServer: method(LIBSSH2_METHOD_COMP_CS),
            compressionServerToClient: method(LIBSSH2_METHOD_COMP_SC)
        )
    }

    func presentedHostKey() -> SSHHostKey {
        let method = libssh2_session_methods(session, LIBSSH2_METHOD_HOSTKEY)
        let algorithm = method.map { String(cString: $0) } ?? "unknown"
        var fingerprint = ""
        if let hash = libssh2_hostkey_hash(session, LIBSSH2_HOSTKEY_HASH_SHA256) {
            let bytes = hash.withMemoryRebound(to: UInt8.self, capacity: 32) { Data(bytes: $0, count: 32) }
            let encoded = bytes.base64EncodedString().replacingOccurrences(of: "=", with: "")
            fingerprint = "SHA256:" + encoded
        }
        return SSHHostKey(
            host: configuration.host, port: configuration.port, algorithm: algorithm, fingerprint: fingerprint
        )
    }
}

enum SSHErrorMapping {
    static func error(code: Int32, message: String, context: String) -> SSHError {
        let text = message.isEmpty ? context : "\(context): \(message)"
        switch code {
        case LIBSSH2_ERROR_SOCKET_DISCONNECT, LIBSSH2_ERROR_SOCKET_SEND, LIBSSH2_ERROR_SOCKET_RECV,
             LIBSSH2_ERROR_BANNER_RECV, LIBSSH2_ERROR_BANNER_SEND, LIBSSH2_ERROR_SOCKET_TIMEOUT,
             LIBSSH2_ERROR_BAD_SOCKET, LIBSSH2_ERROR_SOCKET_NONE:
            return .disconnected(.peerClosed, text)
        case LIBSSH2_ERROR_TIMEOUT:
            return .timedOut(text)
        case LIBSSH2_ERROR_AUTHENTICATION_FAILED, LIBSSH2_ERROR_PUBLICKEY_UNVERIFIED, LIBSSH2_ERROR_PASSWORD_EXPIRED:
            return .authenticationFailed(text)
        case LIBSSH2_ERROR_FILE, LIBSSH2_ERROR_KEYFILE_AUTH_FAILED:
            return .invalidPrivateKey(text)
        case LIBSSH2_ERROR_CHANNEL_FAILURE:
            return .channelRefused(refusal(from: message), text)
        case LIBSSH2_ERROR_REQUEST_DENIED, LIBSSH2_ERROR_CHANNEL_REQUEST_DENIED:
            return .channelRefused(.requestDenied, text)
        case LIBSSH2_ERROR_CHANNEL_CLOSED, LIBSSH2_ERROR_CHANNEL_EOF_SENT, LIBSSH2_ERROR_CHANNEL_UNKNOWN:
            return .closed
        default:
            return .protocolFailure(code: code, text)
        }
    }

    /// libssh2 only reports a channel open's reason code in its message text.
    static func refusal(from message: String) -> ChannelRefusal {
        if message.contains("administratively prohibited") { return .administrativelyProhibited }
        if message.contains("connect failed") { return .connectFailed }
        if message.contains("unknown channel type") { return .unknownChannelType }
        if message.contains("resource shortage") { return .resourceShortage }
        return .other
    }

    /// True for failures of one channel, request or auth attempt. Anything else means the transport
    /// or its keys cannot be trusted any more, so the connection has to go.
    static func isConnectionUsable(after code: Int32) -> Bool {
        switch code {
        case LIBSSH2_ERROR_AUTHENTICATION_FAILED, LIBSSH2_ERROR_PUBLICKEY_UNVERIFIED, LIBSSH2_ERROR_PASSWORD_EXPIRED,
             LIBSSH2_ERROR_FILE, LIBSSH2_ERROR_KEYFILE_AUTH_FAILED, LIBSSH2_ERROR_METHOD_NOT_SUPPORTED,
             LIBSSH2_ERROR_CHANNEL_FAILURE, LIBSSH2_ERROR_CHANNEL_REQUEST_DENIED, LIBSSH2_ERROR_REQUEST_DENIED,
             LIBSSH2_ERROR_CHANNEL_CLOSED, LIBSSH2_ERROR_CHANNEL_EOF_SENT, LIBSSH2_ERROR_CHANNEL_UNKNOWN,
             LIBSSH2_ERROR_CHANNEL_WINDOW_FULL, LIBSSH2_ERROR_SFTP_PROTOCOL, LIBSSH2_ERROR_INVAL,
             LIBSSH2_ERROR_BUFFER_TOO_SMALL, LIBSSH2_ERROR_EAGAIN:
            return true
        default:
            return false
        }
    }
}
