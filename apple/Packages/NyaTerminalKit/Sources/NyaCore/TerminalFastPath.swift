import Foundation
import nyaterminal_coreFFI

/// Zero-overhead C-ABI fast-path bridge connecting a Rust terminal stream token
/// straight into a native `libghostty` surface without UniFFI byte serialization overhead.
///
/// Ownership & thread safety:
/// - `SinkBox` ownership is transferred to Rust via `Unmanaged.passRetained(box).toOpaque()`.
/// - Rust's `RegisteredSink::drop` invokes the `onDrop` trampoline strictly AFTER all in-flight
///   callbacks have drained and the sink is permanently unreachable, guaranteeing zero UAF.
public final class TerminalFastPathBridge: @unchecked Sendable {
    public let streamToken: UInt64

    private final class SinkBox {
        let onBytes: (Data, Bool, Bool, UInt64, UInt64) -> Void
        let onResize: (UInt16, UInt16, String?) -> Void
        let onClosed: (Int32) -> Void
        let onDisconnected: () -> Void

        init(
            onBytes: @escaping (Data, Bool, Bool, UInt64, UInt64) -> Void,
            onResize: @escaping (UInt16, UInt16, String?) -> Void,
            onClosed: @escaping (Int32) -> Void,
            onDisconnected: @escaping () -> Void
        ) {
            self.onBytes = onBytes
            self.onResize = onResize
            self.onClosed = onClosed
            self.onDisconnected = onDisconnected
        }
    }

    private let initialPaused: Bool
    private var sinkBox: SinkBox?
    private var activated = false
    private var invalidated = false
    private let lock = NSLock()

    /// Creates an inactive fast-path bridge. Call `activate()` ONLY AFTER publishing the bridge
    /// into caller-side state (e.g. `fastPathBox`) so synchronous pending-event replay inside
    /// `nyaterminal_register_stream_sink` observes the installed bridge immediately.
    public init(
        streamToken: UInt64,
        initialPaused: Bool = false,
        onBytes: @escaping (Data, Bool, Bool, UInt64, UInt64) -> Void,
        onResize: @escaping (UInt16, UInt16, String?) -> Void,
        onClosed: @escaping (Int32) -> Void,
        onDisconnected: @escaping () -> Void = {}
    ) {
        self.streamToken = streamToken
        self.initialPaused = initialPaused
        self.sinkBox = SinkBox(
            onBytes: onBytes,
            onResize: onResize,
            onClosed: onClosed,
            onDisconnected: onDisconnected
        )
    }

    /// Registers the C-ABI stream sink with Rust and transfers `SinkBox` ownership to Rust.
    /// Idempotent and no-op if already activated or invalidated.
    public func activate() {
        lock.lock()
        guard !activated, !invalidated, let box = sinkBox else {
            lock.unlock()
            return
        }
        activated = true
        sinkBox = nil
        lock.unlock()

        if initialPaused {
            nyaterminal_set_stream_paused(streamToken, true)
        }
        let unmanaged = Unmanaged.passRetained(box)

        nyaterminal_register_stream_sink(
            streamToken,
            unmanaged.toOpaque(),
            { ctx, ptr, len, isSnapshot, resync, epoch, seq in
                guard let ctx else { return }
                let data: Data
                if let ptr, len > 0 {
                    data = Data(bytes: ptr, count: len)
                } else {
                    guard isSnapshot else { return }
                    data = Data()
                }
                let sink = Unmanaged<SinkBox>.fromOpaque(ctx).takeUnretainedValue()
                sink.onBytes(data, isSnapshot, resync, epoch, seq)
            },
            { ctx, cols, rows, controllerPtr in
                guard let ctx else { return }
                let sink = Unmanaged<SinkBox>.fromOpaque(ctx).takeUnretainedValue()
                let controller = controllerPtr.map { String(cString: $0) }
                sink.onResize(cols, rows, controller)
            },
            { ctx, exitCode in
                guard let ctx else { return }
                let sink = Unmanaged<SinkBox>.fromOpaque(ctx).takeUnretainedValue()
                sink.onClosed(exitCode)
            },
            { ctx in
                guard let ctx else { return }
                let sink = Unmanaged<SinkBox>.fromOpaque(ctx).takeUnretainedValue()
                sink.onDisconnected()
            },
            { ctx in
                guard let ctx else { return }
                Unmanaged<SinkBox>.fromOpaque(ctx).release()
            }
        )

        // If `invalidate()` raced after releasing `lock` and before `nyaterminal_register_stream_sink`
        // published the sink, unregister now so no orphaned sink remains registered.
        lock.lock()
        let invalidatedDuringActivate = invalidated
        lock.unlock()
        if invalidatedDuringActivate {
            nyaterminal_unregister_stream_sink(streamToken)
        }
    }

    /// Returns `true` while the underlying Rust stream writer is still registered and its peer
    /// transport is open. Used to distinguish dead streams from transient backpressure (`Full`).
    public var isAlive: Bool {
        nyaterminal_is_stream_alive(streamToken)
    }

    @discardableResult
    public func writeInput(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count > 0 else {
                return false
            }
            return nyaterminal_write_input(streamToken, base, raw.count)
        }
    }

    /// Enqueues a resize/control claim onto the exact same FIFO peer lane as `writeInput` so
    /// resize + subsequent keystrokes never race out of order. Returns `false` if the fast-path
    /// queue is full or unregistered (callers should fall back to async `FleetStore.resizeTerminal`).
    @discardableResult
    public func resizeTerminal(cols: UInt16, rows: UInt16, takeControl: Bool) -> Bool {
        nyaterminal_resize_terminal(streamToken, cols, rows, takeControl)
    }

    /// Signals Ghostty backlog state to Rust's `pump_task` so credit replenishment pauses
    /// while backlogged and flushes immediately once Ghostty drains below lowWater.
    public func setPaused(_ paused: Bool) {
        nyaterminal_set_stream_paused(streamToken, paused)
    }

    public func invalidate() {
        lock.lock()
        let shouldUnregister = !invalidated && activated
        invalidated = true
        sinkBox = nil
        lock.unlock()

        guard shouldUnregister else { return }
        nyaterminal_unregister_stream_sink(streamToken)
    }

    deinit {
        invalidate()
    }
}
