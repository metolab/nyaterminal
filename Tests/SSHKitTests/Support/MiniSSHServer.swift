import COpenSSL
import Darwin
import Foundation

/// Just enough of an SSH server to test password and keyboard-interactive authentication, which an
/// unprivileged `sshd` on macOS cannot do because it cannot check a real password.
///
/// It speaks curve25519-sha256, ssh-ed25519, aes128-ctr and hmac-sha2-256, then authenticates, and
/// after that opens and closes channels on request. With `execHome` set an exec runs for real, with `env -i`, with `$HOME` there, as
/// a login over SSH would, so that a password can go the whole way through a probe and a key installation.
final class MiniSSHServer: @unchecked Sendable {
    struct Behavior: Sendable {
        var methods = ["password", "keyboard-interactive"]
        var password = "correct horse"
        var prompts = ["Password: "]
        var keyboardAnswers = ["correct horse"]
        var execHome: String?
    }

    private let core: MiniCore
    var port: UInt16 { core.port }
    var answers: [[String]] { core.answers }
    var methods: [String] { core.methods }
    var commands: [String] { core.commands }
    var threadNamePrefix: String { core.threadNamePrefix }

    init(behavior: Behavior = Behavior()) throws {
        core = try MiniCore(behavior: behavior)
    }

    deinit {
        core.stop()
    }
}

private final class MiniCore: @unchecked Sendable {
    typealias Behavior = MiniSSHServer.Behavior

    let port: UInt16
    private var threads: ServerThreads?
    private let behavior: Behavior
    private let hostSeed: [UInt8]
    private let lock = NSLock()
    private var seenAnswers: [[String]] = []
    private var seenMethods: [String] = []
    private var seenCommands: [String] = []
    /// Only touched by the connection's thread, and tests make one connection at a time per server.
    private var pendingInput: [UInt32: Data] = [:]
    private var deferredCommands: [UInt32: String] = [:]

    init(behavior: Behavior = Behavior()) throws {
        self.behavior = behavior
        let (listener, boundPort) = try TestSockets.listen()
        port = boundPort
        var seed = [UInt8](repeating: 0, count: 32)
        _ = RAND_bytes(&seed, 32)
        hostSeed = seed
        threads = ServerThreads(listener: listener, name: "mini-\(boundPort)") { [self] client in serve(client) }
    }

    var threadNamePrefix: String { threads?.namePrefix ?? "" }

    func stop() {
        threads?.stop()
    }

    var commands: [String] {
        lock.lock()
        defer { lock.unlock() }
        return seenCommands
    }

    var answers: [[String]] {
        lock.lock()
        defer { lock.unlock() }
        return seenAnswers
    }

    var methods: [String] {
        lock.lock()
        defer { lock.unlock() }
        return seenMethods
    }

    /// `ServerThreads` owns and closes `client`.
    private func serve(_ client: Int32) {
        var session = MiniSession(fd: client, hostSeed: hostSeed)
        try? session.handshake()
        try? authenticate(&session)
    }

    private func authenticate(_ session: inout MiniSession) throws {
        while true {
            var message = MiniReader(try session.receive())
            switch try message.byte() {
            case 5:
                _ = try message.string()
                try session.send(MiniWriter().byte(6).text("ssh-userauth").data)
            case 50:
                try handleAuth(&session, &message)
            case 90:
                try handleChannelOpen(&session, &message)
            case 97:
                try session.send(MiniWriter().byte(97).uint32(try message.uint32()).data)
            case 94:
                let recipient = try message.uint32()
                pendingInput[recipient, default: Data()].append(try message.string())
            case 96:
                try runDeferred(&session, channel: try message.uint32())
            case 98:
                try handleChannelRequest(&session, &message)
            case 80:
                try session.send(MiniWriter().byte(82).data)
            default:
                continue
            }
        }
    }

    /// A key installation reads its key from standard input, so it runs when that has ended. Anything else runs at once.
    private func handleChannelRequest(_ session: inout MiniSession, _ message: inout MiniReader) throws {
        let channel = try message.uint32()
        let kind = String(decoding: try message.string(), as: UTF8.self)
        let wantsReply = try message.byte() != 0
        guard kind == "exec", behavior.execHome != nil else {
            if wantsReply { try session.send(MiniWriter().byte(100).uint32(channel).data) }
            return
        }
        let command = String(decoding: try message.string(), as: UTF8.self)
        if wantsReply { try session.send(MiniWriter().byte(99).uint32(channel).data) }
        if command.contains("authorized_keys") {
            deferredCommands[channel] = command
        } else {
            try run(command, input: Data(), on: &session, channel: channel)
        }
    }

    private func runDeferred(_ session: inout MiniSession, channel: UInt32) throws {
        guard let command = deferredCommands.removeValue(forKey: channel) else { return }
        try run(command, input: pendingInput.removeValue(forKey: channel) ?? Data(), on: &session, channel: channel)
    }

    private func run(_ command: String, input: Data, on session: inout MiniSession, channel: UInt32) throws {
        guard let home = behavior.execHome else { return }
        lock.lock()
        seenCommands.append(command)
        lock.unlock()
        var status: UInt32 = 0
        var output = ""
        do {
            output = try BoundedProcess.run(
                "/usr/bin/env", ["-i", "HOME=\(home)", "PATH=/usr/bin:/bin", "/bin/sh", "-c", "cd \"$HOME\"; \(command)"],
                input: input, timeout: 15
            )
        } catch let failure as BoundedProcess.Failure {
            status = UInt32(bitPattern: failure.status)
            output = failure.output
        }
        if !output.isEmpty { try session.send(MiniWriter().byte(94).uint32(channel).text(output).data) }
        try session.send(MiniWriter().byte(98).uint32(channel).text("exit-status").byte(0).uint32(status).data)
        try session.send(MiniWriter().byte(96).uint32(channel).data)
        try session.send(MiniWriter().byte(97).uint32(channel).data)
    }

    private func handleChannelOpen(_ session: inout MiniSession, _ message: inout MiniReader) throws {
        _ = try message.string()
        let sender = try message.uint32()
        let reply = MiniWriter().byte(91).uint32(sender).uint32(sender).uint32(1 << 20).uint32(32768)
        try session.send(reply.data)
    }

    private func handleAuth(_ session: inout MiniSession, _ message: inout MiniReader) throws {
        _ = try message.string()
        _ = try message.string()
        let method = String(decoding: try message.string(), as: UTF8.self)
        lock.lock()
        seenMethods.append(method)
        lock.unlock()
        var success = false
        if behavior.methods.contains(method) {
            if method == "password" {
                _ = try message.byte()
                success = String(decoding: try message.string(), as: UTF8.self) == behavior.password
            } else if method == "keyboard-interactive" {
                success = try keyboardInteractive(&session)
            }
        }
        if success {
            try session.send(MiniWriter().byte(52).data)
        } else {
            try session.send(MiniWriter().byte(51).text(behavior.methods.joined(separator: ",")).byte(0).data)
        }
    }

    private func keyboardInteractive(_ session: inout MiniSession) throws -> Bool {
        var request = MiniWriter().byte(60).text("name").text("instruction").text("").uint32(UInt32(behavior.prompts.count))
        for prompt in behavior.prompts { request = request.text(prompt).byte(0) }
        try session.send(request.data)
        var response = MiniReader(try session.receive())
        guard try response.byte() == 61 else { return false }
        let count = try response.uint32()
        var given: [String] = []
        for _ in 0..<count { given.append(String(decoding: try response.string(), as: UTF8.self)) }
        lock.lock()
        seenAnswers.append(given)
        lock.unlock()
        return given == behavior.keyboardAnswers
    }
}

struct MiniFailure: Error {}

struct MiniWriter {
    var data = Data()

    func byte(_ value: UInt8) -> MiniWriter {
        var copy = self
        copy.data.append(value)
        return copy
    }

    func uint32(_ value: UInt32) -> MiniWriter {
        var copy = self
        withUnsafeBytes(of: value.bigEndian) { copy.data.append(contentsOf: $0) }
        return copy
    }

    func string(_ value: Data) -> MiniWriter {
        var copy = uint32(UInt32(value.count))
        copy.data.append(value)
        return copy
    }

    func text(_ value: String) -> MiniWriter { string(Data(value.utf8)) }
}

struct MiniReader {
    var data: Data

    init(_ data: Data) {
        self.data = Data(data)
    }

    mutating func byte() throws -> UInt8 {
        guard let first = data.first else { throw MiniFailure() }
        data = Data(data.dropFirst())
        return first
    }

    mutating func uint32() throws -> UInt32 {
        guard data.count >= 4 else { throw MiniFailure() }
        let value = data.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        data = Data(data.dropFirst(4))
        return value
    }

    mutating func string() throws -> Data {
        let length = Int(try uint32())
        guard data.count >= length else { throw MiniFailure() }
        let value = Data(data.prefix(length))
        data = Data(data.dropFirst(length))
        return value
    }
}

/// The transport: banner, one key exchange, then encrypted packets.
struct MiniSession {
    let fd: Int32
    let hostSeed: [UInt8]
    private var outbound: AESCTR?
    private var inbound: AESCTR?
    private var outboundMAC = Data()
    private var inboundMAC = Data()
    private var sendSequence: UInt32 = 0
    private var receiveSequence: UInt32 = 0
    private static let serverBanner = "SSH-2.0-NyaMini_1.0"

    init(fd: Int32, hostSeed: [UInt8]) {
        self.fd = fd
        self.hostSeed = hostSeed
    }

    mutating func handshake() throws {
        try writeAll(Data((Self.serverBanner + "\r\n").utf8))
        let clientBanner = try readLine()
        let serverInit = kexInit()
        try send(serverInit)
        var clientInit = try receive()
        while clientInit.first != 20 { clientInit = try receive() }
        var ecdh = MiniReader(try receive())
        guard try ecdh.byte() == 30 else { throw MiniFailure() }
        let clientPublic = try ecdh.string()
        let (hash, sharedSecret) = try reply(
            clientBanner: clientBanner, clientInit: clientInit, serverInit: serverInit, clientPublic: clientPublic
        )
        try send(MiniWriter().byte(21).data)
        var newKeys = try receive()
        while newKeys.first != 21 { newKeys = try receive() }
        installKeys(hash: hash, sharedSecret: sharedSecret)
    }

    private func kexInit() -> Data {
        var cookie = [UInt8](repeating: 0, count: 16)
        _ = RAND_bytes(&cookie, 16)
        var writer = MiniWriter().byte(20)
        writer.data.append(contentsOf: cookie)
        for list in ["curve25519-sha256", "ssh-ed25519", "aes128-ctr", "aes128-ctr", "hmac-sha2-256", "hmac-sha2-256",
                     "none", "none", "", ""] {
            writer = writer.text(list)
        }
        return writer.byte(0).uint32(0).data
    }

    private mutating func reply(
        clientBanner: String, clientInit: Data, serverInit: Data, clientPublic: Data
    ) throws -> (hash: Data, sharedSecret: Data) {
        let hostPublic = try MiniCrypto.ed25519Public(seed: hostSeed)
        let hostBlob = MiniWriter().text("ssh-ed25519").string(hostPublic).data
        let (serverPublic, shared) = try MiniCrypto.x25519(peerPublic: clientPublic)
        let hashInput = MiniWriter()
            .text(clientBanner).text(Self.serverBanner).string(clientInit).string(serverInit)
            .string(hostBlob).string(clientPublic).string(serverPublic).string(MiniCrypto.mpint(shared)).data
        let hash = MiniCrypto.sha256(hashInput)
        let signature = try MiniCrypto.ed25519Sign(seed: hostSeed, message: hash)
        let signatureBlob = MiniWriter().text("ssh-ed25519").string(signature).data
        try send(MiniWriter().byte(31).string(hostBlob).string(serverPublic).string(signatureBlob).data)
        return (hash, shared)
    }

    private mutating func installKeys(hash: Data, sharedSecret: Data) {
        let secret = MiniWriter().string(MiniCrypto.mpint(sharedSecret)).data
        func derive(_ letter: Character, _ length: Int) -> Data {
            var input = secret + hash
            input.append(letter.asciiValue ?? 0)
            input.append(hash)
            return MiniCrypto.sha256(input).prefix(length)
        }
        inbound = AESCTR(key: derive("C", 16), iv: derive("A", 16))
        outbound = AESCTR(key: derive("D", 16), iv: derive("B", 16))
        inboundMAC = derive("E", 32)
        outboundMAC = derive("F", 32)
    }

    mutating func send(_ payload: Data) throws {
        let block = outbound == nil ? 8 : 16
        var padding = block - (5 + payload.count) % block
        if padding < 4 { padding += block }
        var packet = MiniWriter().uint32(UInt32(1 + payload.count + padding)).byte(UInt8(padding)).data
        packet.append(payload)
        packet.append(Data(count: padding))
        var wire = packet
        if let outbound {
            wire = outbound.crypt(packet)
            wire.append(MiniCrypto.hmac(key: outboundMAC, MiniWriter().uint32(sendSequence).data + packet))
        }
        sendSequence &+= 1
        try writeAll(wire)
    }

    mutating func receive() throws -> Data {
        let block = inbound == nil ? 8 : 16
        var plain = try decrypted(try readExactly(block))
        let length = Int(try MiniReader(plain).readLength())
        guard length > 0, length < 1 << 20, (length + 4) % block == 0 else { throw MiniFailure() }
        plain.append(try decrypted(try readExactly(length + 4 - block)))
        if inbound != nil { _ = try readExactly(32) }
        receiveSequence &+= 1
        let padding = Int(plain[plain.startIndex + 4])
        return Data(plain.dropFirst(5).dropLast(padding))
    }

    private func decrypted(_ data: Data) throws -> Data {
        inbound?.crypt(data) ?? data
    }

    private func writeAll(_ data: Data) throws {
        var offset = 0
        while offset < data.count {
            let sent = data.withUnsafeBytes { write(fd, $0.baseAddress! + offset, data.count - offset) }
            guard sent > 0 else { throw MiniFailure() }
            offset += sent
        }
    }

    private func readExactly(_ count: Int) throws -> Data {
        var data = Data(count: count)
        var offset = 0
        while offset < count {
            let got = data.withUnsafeMutableBytes { read(fd, $0.baseAddress! + offset, count - offset) }
            guard got > 0 else { throw MiniFailure() }
            offset += got
        }
        return data
    }

    private func readLine() throws -> String {
        var bytes: [UInt8] = []
        while bytes.count < 256 {
            let byte = try readExactly(1)[0]
            if byte == 10 { break }
            if byte != 13 { bytes.append(byte) }
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

private extension MiniReader {
    func readLength() throws -> UInt32 {
        var copy = self
        return try copy.uint32()
    }
}

final class AESCTR: @unchecked Sendable {
    private let context: OpaquePointer

    init(key: Data, iv: Data) {
        context = EVP_CIPHER_CTX_new()!
        EVP_EncryptInit_ex(context, EVP_aes_128_ctr(), nil, [UInt8](key), [UInt8](iv))
    }

    deinit {
        EVP_CIPHER_CTX_free(context)
    }

    func crypt(_ data: Data) -> Data {
        var output = [UInt8](repeating: 0, count: data.count + 16)
        var length: Int32 = 0
        EVP_EncryptUpdate(context, &output, &length, [UInt8](data), Int32(data.count))
        return Data(output.prefix(Int(length)))
    }
}

enum MiniCrypto {
    static func sha256(_ data: Data) -> Data {
        var digest = [UInt8](repeating: 0, count: 32)
        var length: UInt32 = 0
        EVP_Digest([UInt8](data), data.count, &digest, &length, EVP_sha256(), nil)
        return Data(digest)
    }

    static func hmac(key: Data, _ data: Data) -> Data {
        var out = [UInt8](repeating: 0, count: 32)
        var length = 0
        _ = EVP_Q_mac(nil, "HMAC", nil, "SHA256", nil, [UInt8](key), key.count, [UInt8](data), data.count, &out, 32, &length)
        return Data(out)
    }

    static func mpint(_ bigEndian: Data) -> Data {
        var bytes = Data(bigEndian.drop { $0 == 0 })
        if let first = bytes.first, first & 0x80 != 0 { bytes.insert(0, at: 0) }
        return bytes
    }

    static func ed25519Public(seed: [UInt8]) throws -> Data {
        guard let key = EVP_PKEY_new_raw_private_key(EVP_PKEY_ED25519, nil, seed, seed.count) else { throw MiniFailure() }
        defer { EVP_PKEY_free(key) }
        var bytes = [UInt8](repeating: 0, count: 32)
        var length = 32
        EVP_PKEY_get_raw_public_key(key, &bytes, &length)
        return Data(bytes)
    }

    static func ed25519Sign(seed: [UInt8], message: Data) throws -> Data {
        guard let key = EVP_PKEY_new_raw_private_key(EVP_PKEY_ED25519, nil, seed, seed.count),
              let context = EVP_MD_CTX_new() else { throw MiniFailure() }
        defer {
            EVP_PKEY_free(key)
            EVP_MD_CTX_free(context)
        }
        var signature = [UInt8](repeating: 0, count: 64)
        var length = 64
        EVP_DigestSignInit(context, nil, nil, nil, key)
        EVP_DigestSign(context, &signature, &length, [UInt8](message), message.count)
        return Data(signature)
    }

    /// Returns our public value and the shared secret, as the big endian number SSH hashes.
    static func x25519(peerPublic: Data) throws -> (Data, Data) {
        var seed = [UInt8](repeating: 0, count: 32)
        _ = RAND_bytes(&seed, 32)
        guard let key = EVP_PKEY_new_raw_private_key(EVP_PKEY_X25519, nil, seed, 32),
              let peer = EVP_PKEY_new_raw_public_key(EVP_PKEY_X25519, nil, [UInt8](peerPublic), peerPublic.count),
              let context = EVP_PKEY_CTX_new(key, nil) else { throw MiniFailure() }
        defer {
            EVP_PKEY_free(key)
            EVP_PKEY_free(peer)
            EVP_PKEY_CTX_free(context)
        }
        var publicBytes = [UInt8](repeating: 0, count: 32)
        var publicLength = 32
        EVP_PKEY_get_raw_public_key(key, &publicBytes, &publicLength)
        var shared = [UInt8](repeating: 0, count: 32)
        var sharedLength = 32
        guard EVP_PKEY_derive_init(context) == 1, EVP_PKEY_derive_set_peer(context, peer) == 1,
              EVP_PKEY_derive(context, &shared, &sharedLength) == 1 else { throw MiniFailure() }
        return (Data(publicBytes), Data(shared))
    }
}
