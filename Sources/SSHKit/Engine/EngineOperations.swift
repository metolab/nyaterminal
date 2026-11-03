import CLibSSH2
import Foundation

extension ConnectionEngine {
    /// Runs `step` on the engine thread, retrying while it returns `nil`, and returns its result.
    ///
    /// Cancellation and `timeout` answer the caller at once. A step that already started runs to its
    /// end regardless, because libssh2's state cannot be abandoned half way, and `discard` then
    /// cleans up the result nobody is waiting for.
    func run<Value: Sendable>(
        queue: OpQueue? = nil,
        timeout: Duration? = nil,
        label: String,
        discard: ((ConnectionEngine, Value) -> Void)? = nil,
        step: @escaping (ConnectionEngine) throws -> Value?
    ) async throws -> Value {
        let completion = Completion<Value>()
        let pending = PendingOperation(
            queue: queue, deadline: timeout.map(PollDeadline.init(after:)), label: label,
            completion: completion, discard: discard, step: step
        )
        let value = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                completion.install(continuation)
                let posted = post { pending.enqueue(on: $0) }
                if !posted { completion.fail(terminationError ?? .disconnected(.local, "closed")) }
            }
        } onCancel: {
            completion.fail(.cancelled)
            waker.wake()
        }
        // The continuation already orders this after the engine's work, but inside the uninstrumented
        // runtime. Taking the lock the engine released shows that order to ThreadSanitizer too.
        _ = completion.isResolved
        return value
    }

    // MARK: Handshake and authentication

    func performHandshake() async throws -> SSHHostKey {
        try await run(timeout: configuration.handshakeTimeout, label: "handshake") { engine in
            let code = libssh2_session_handshake(engine.session, engine.fd)
            guard try engine.finished(code, context: "handshake") else { return nil }
            return engine.presentedHostKey()
        }
    }

    func authenticate() async throws {
        let attempt = AuthenticationAttempt(configuration: configuration, context: context)
        let boxed = EngineOnly(attempt)
        _ = try await run(timeout: configuration.handshakeTimeout, label: "authentication") { engine -> Bool? in
            let done = try boxed.value.step(engine)
            if done { engine.authenticated = true }
            return done ? true : nil
        }
        post { engine in engine.startKeepalive() }
    }
}

/// An operation on its way to the engine thread, which is the only place its closures run.
private struct PendingOperation<Value: Sendable>: @unchecked Sendable { // See above.
    let queue: OpQueue?
    let deadline: PollDeadline?
    let label: String
    let completion: Completion<Value>
    let discard: ((ConnectionEngine, Value) -> Void)?
    let step: (ConnectionEngine) throws -> Value?

    func enqueue(on engine: ConnectionEngine) {
        let operation = EngineOp(
            deadline: deadline,
            timeoutLabel: label,
            isAbandoned: { completion.isResolved },
            failure: { completion.fail($0) },
            step: { self.runStep(on: $0) }
        )
        (queue ?? engine.controlQueue).append(operation)
    }

    private func runStep(on engine: ConnectionEngine) -> EngineOp.Outcome {
        do {
            guard let value = try step(engine) else { return .blocked }
            if !completion.succeed(value) { discard?(engine, value) }
        } catch let error as SSHError {
            completion.fail(error)
        } catch {
            completion.fail(.protocolFailure(code: -1, "\(error)"))
        }
        return .finished
    }
}

/// Steps through one authentication method, or for a password through password and then
/// keyboard-interactive, depending on what the server offers.
private final class AuthenticationAttempt {
    private enum Phase {
        case listMethods(password: String)
        case password(String, keyboardFallback: Bool)
        case keyboardInteractive
        case privateKey(pem: Data, passphrase: String?)
    }

    private var phase: Phase
    private let user: String

    init(configuration: SSHConfiguration, context: SessionContext) {
        user = configuration.user
        switch configuration.authentication {
        case .privateKey(let pem, let passphrase):
            phase = .privateKey(pem: pem, passphrase: passphrase)
        case .password(let password):
            phase = .listMethods(password: password)
            context.promptResponder = { prompts in prompts.prompts.map { _ in password } }
        case .keyboardInteractive(let responder):
            phase = .keyboardInteractive
            context.promptResponder = responder
        }
    }

    /// True once authenticated.
    func step(_ engine: ConnectionEngine) throws -> Bool {
        switch phase {
        case .listMethods(let password):
            return try listMethods(engine, password: password)
        case .password(let password, let fallback):
            return try tryPassword(engine, password: password, keyboardFallback: fallback)
        case .keyboardInteractive:
            let code = user.withCString {
                libssh2_userauth_keyboard_interactive_ex(
                    engine.session, $0, UInt32(user.utf8.count), keyboardInteractiveCallback
                )
            }
            return try engine.finished(code, context: "keyboard-interactive authentication")
        case .privateKey(let pem, let passphrase):
            return try tryKey(engine, pem: pem, passphrase: passphrase)
        }
    }

    private func listMethods(_ engine: ConnectionEngine, password: String) throws -> Bool {
        let list = user.withCString { libssh2_userauth_list(engine.session, $0, UInt32(user.utf8.count)) }
        guard let list else {
            if libssh2_userauth_authenticated(engine.session) != 0 { return true }
            try engine.noteNullResult(context: "listing authentication methods")
            return false
        }
        let methods = String(cString: list).split(separator: ",").map(String.init)
        let keyboard = methods.contains("keyboard-interactive")
        if methods.contains("password") {
            phase = .password(password, keyboardFallback: keyboard)
        } else if keyboard {
            phase = .keyboardInteractive
        } else {
            let offered = methods.joined(separator: ", ")
            throw SSHError.authenticationFailed("the server offers no password method, only: \(offered)")
        }
        return try step(engine)
    }

    private func tryPassword(_ engine: ConnectionEngine, password: String, keyboardFallback: Bool) throws -> Bool {
        let code = user.withCString { name in
            password.withCString { secret in
                libssh2_userauth_password_ex(
                    engine.session, name, UInt32(user.utf8.count), secret, UInt32(password.utf8.count), nil
                )
            }
        }
        if code == LIBSSH2_ERROR_AUTHENTICATION_FAILED, keyboardFallback {
            phase = .keyboardInteractive
            return try step(engine)
        }
        return try engine.finished(code, context: "password authentication")
    }

    private func tryKey(_ engine: ConnectionEngine, pem: Data, passphrase: String?) throws -> Bool {
        let code = pem.withUnsafeBytes { raw -> Int32 in
            let base = raw.bindMemory(to: CChar.self).baseAddress
            return user.withCString { name in
                libssh2_userauth_publickey_frommemory(
                    engine.session, name, user.utf8.count, nil, 0, base, raw.count, passphrase
                )
            }
        }
        return try engine.finished(code, context: "public key authentication")
    }
}

// MARK: Opening channels

extension ConnectionEngine {
    func openExec(_ command: String) async throws -> ChannelCore {
        let machine = EngineOnly(ExecOpenMachine(command: command))
        return try await run(
            timeout: configuration.channelOpenTimeout, label: "opening an exec channel",
            discard: { engine, core in engine.adopted(core)?.core.requestClose() },
            step: { engine in try machine.value.step(engine) }
        )
    }

    func openStreamLocal(_ path: String) async throws -> ChannelCore {
        try await run(
            timeout: configuration.channelOpenTimeout, label: "opening a socket channel",
            discard: { engine, core in engine.adopted(core)?.core.requestClose() },
            step: { engine in
                let raw = path.withCString {
                    libssh2_channel_direct_streamlocal_ex(engine.session, $0, "127.0.0.1", 0)
                }
                guard let raw else {
                    try engine.noteNullResult(context: "connecting to socket \(path)")
                    return nil
                }
                return engine.register(raw, countsAsSession: false, hasStderr: false)
            }
        )
    }

    /// Wraps a just-opened libssh2 channel for pumping.
    func register(_ raw: OpaquePointer, countsAsSession: Bool, hasStderr: Bool) -> ChannelCore {
        let core = ChannelCore(waker: waker, inboundLimit: configuration.inboundBufferLimit)
        channels.append(EngineChannel(raw: raw, core: core, countsAsSession: countsAsSession, hasStderr: hasStderr))
        stats.opened(countsAsSession: countsAsSession)
        return core
    }

    func adopted(_ core: ChannelCore) -> EngineChannel? {
        channels.first { $0.core === core }
    }
}

/// Opening a session channel and starting a command are two round trips with separate state.
private final class ExecOpenMachine {
    private let command: String
    private var raw: OpaquePointer?

    init(command: String) {
        self.command = command
    }

    func step(_ engine: ConnectionEngine) throws -> ChannelCore? {
        if raw == nil {
            raw = "session".withCString {
                libssh2_channel_open_ex(
                    engine.session, $0, 7, engine.configuration.channelWindow, 32768, nil, 0
                )
            }
            if raw == nil {
                try engine.noteNullResult(context: "opening an exec channel")
                return nil
            }
        }
        return try startCommand(engine)
    }

    private func startCommand(_ engine: ConnectionEngine) throws -> ChannelCore? {
        let length = UInt32(command.utf8.count)
        let code = command.withCString {
            libssh2_channel_process_startup(raw, "exec", 4, $0, length)
        }
        do {
            guard try engine.finished(code, context: "starting a command") else { return nil }
        } catch {
            if let raw { engine.discardChannel(raw) }
            throw error
        }
        guard let raw else { return nil }
        return engine.register(raw, countsAsSession: true, hasStderr: true)
    }
}

extension ConnectionEngine {
    /// Closes a channel that never became a stream, as the pump would close one.
    func discardChannel(_ raw: OpaquePointer) {
        let core = register(raw, countsAsSession: true, hasStderr: false)
        core.requestClose()
    }
}
