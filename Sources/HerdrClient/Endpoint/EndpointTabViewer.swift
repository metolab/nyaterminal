import Domain
import Foundation
import HostLink
import TerminalBackend

/// What the viewer needs from the rest of the backend.
struct EndpointViewerContext: Sendable {
    /// Opens a client connection and says hello with it.
    let open: @Sendable (EndpointHello) async throws -> EndpointSession
    let whereabouts: @Sendable (PaneID) async -> EndpointPaneWhereabouts
    /// herdr's layout of a tab as the API last said, for the first size to ask for before any surface came.
    var layout: @Sendable (TabID) async -> TabLayout? = { _ in nil }
    /// After the last pane left, or the connection ended: the registry forgets this viewer.
    let ended: @Sendable (EndpointTabViewer) async -> Void
    /// How long a viewer with no pane left stays connected, for the one that comes right back.
    var linger: Duration = .seconds(2)
    /// How long the first pane waits before connecting, for the others of its tab that attach with it: a hello at one pane's size
    /// would have herdr lay a split tab out at that size first, and every program in it redraw twice.
    var gathering: Duration = .milliseconds(80)
}

/// One tab of one machine, through one client connection to herdr's endpoint: herdr lays the tab out at this client's size, and
/// each pane's part of the surface goes to that pane's terminal. Panes subscribe and pull their frames; nothing is encoded for
/// a pane that is not asking. See "The viewer is a tab, not a pane" in docs/BACKENDS.md.
actor EndpointTabViewer {
    let tab: TabID
    let context: EndpointViewerContext
    var session: EndpointSession?
    var state = EndpointSurfaceState()
    var subscribers: [UUID: EndpointSubscriber] = [:]
    /// Why it cannot go on, once it cannot.
    var failure: TerminalStreamFailure?
    var hasSnapshot = false
    var snapshotWaiters: [CheckedContinuation<Void, Never>] = []
    var running: Task<Void, Never>?
    /// The connection being made, which every pane that subscribes meanwhile waits for.
    var connecting: Task<EndpointSession, any Error>?
    var lingering: Task<Void, Never>?
    /// The size and panes of the last surface that showed this tab.
    var ownLayout: (size: EndpointGrid, panes: [String: EndpointPane])?
    /// What was last asked of the server, so that one change is not asked twice while it is on its way.
    var asked = EndpointAsked()
    /// Closed for having no pane left, not for anything wrong.
    var wasRetired = false

    init(tab: TabID, context: EndpointViewerContext) {
        self.tab = tab
        self.context = context
    }

    // MARK: Panes

    /// Adds a pane's terminal, connecting first if this is the first. Throws `TerminalStreamFailure`.
    func subscribe(pane: PaneID, grid: EndpointGrid) async throws -> (UUID, EndpointSession) {
        lingering?.cancel()
        lingering = nil
        if let failure { throw failure }
        let id = UUID()
        subscribers[id] = EndpointSubscriber(pane: pane.rawValue, grid: grid)
        do {
            let session = try await connected(grid: grid)
            markDirty([pane.rawValue])
            return (id, session)
        } catch {
            subscribers[id] = nil
            throw Self.streamFailure(error)
        }
    }

    private func connected(grid: EndpointGrid) async throws -> EndpointSession {
        if let session { return session }
        if let failure { throw failure }
        if let connecting { return try await connecting.value }
        let task = Task { try await self.connect(grid: grid) }
        connecting = task
        defer { connecting = nil }
        return try await task.value
    }

    private func connect(grid: EndpointGrid) async throws -> EndpointSession {
        try? await Task.sleep(for: context.gathering)
        var hello = EndpointHello()
        let size = EndpointSizing.initial(for: wants(), layout: await context.layout(tab)) ?? grid
        hello.surfaceSize = EndpointHelloSize(cols: size.cols, rows: size.rows)
        let session = try await context.open(hello)
        if let failure {
            // Ended while the handshake was on its way: nothing is left to hold this connection.
            await session.close()
            throw failure
        }
        self.session = session
        asked.size = size
        running = Task { await self.run(session) }
        return session
    }

    func unsubscribe(_ id: UUID) {
        guard let subscriber = subscribers.removeValue(forKey: id) else { return }
        subscriber.waiter?.resume()
        guard subscribers.isEmpty else {
            reconsider()
            return
        }
        let linger = context.linger
        lingering = Task {
            try? await Task.sleep(for: linger)
            guard !Task.isCancelled else { return }
            await self.closeIfUnused()
        }
    }

    private func closeIfUnused() async {
        guard subscribers.isEmpty else { return }
        wasRetired = true
        await end(.cancelled)
    }

    /// The next record for a pane: what changed since it last asked, a copy, or how it ended. Waits for a change.
    func next(_ id: UUID) async throws -> TerminalRecord? {
        while true {
            if Task.isCancelled { throw TerminalStreamFailure.cancelled }
            guard var subscriber = subscribers[id] else { throw TerminalStreamFailure.cancelled }
            if !subscriber.clipboard.isEmpty {
                let copied = subscriber.clipboard.removeFirst()
                subscribers[id] = subscriber
                return .clipboard(copied)
            }
            if let reason = subscriber.closed {
                if subscriber.saidClosed { return nil }
                subscribers[id]?.saidClosed = true
                return .closed(reason)
            }
            if let failure { throw failure }
            if subscriber.dirty {
                subscriber.dirty = false
                let frame = state.content(of: subscriber.pane).flatMap { subscriber.draw($0) }
                if let frame, frame.full {
                    EndpointLog.log.debug(
                        "pane \(subscriber.pane, privacy: .public): drawn at \(frame.width)x\(frame.height)"
                    )
                }
                subscribers[id] = subscriber
                if let frame { return .frame(frame) }
                continue
            }
            await wait(id)
        }
    }

    private func wait(_ id: UUID) async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard let subscriber = subscribers[id], !subscriber.dirty, subscriber.closed == nil, failure == nil,
                      subscriber.clipboard.isEmpty else {
                    continuation.resume()
                    return
                }
                subscribers[id]?.waiter = continuation
            }
        } onCancel: {
            Task { await self.wake(id) }
        }
    }

    func wakeSubscriber(_ id: UUID) {
        wake(id)
    }

    private func wake(_ id: UUID) {
        subscribers[id]?.waiter?.resume()
        subscribers[id]?.waiter = nil
    }

    func markDirty(_ panes: Set<String>) {
        for (id, subscriber) in subscribers where panes.contains(subscriber.pane) {
            subscribers[id]?.dirty = true
            wake(id)
        }
    }

    func setGrid(_ id: UUID, _ grid: EndpointGrid) {
        guard let pane = subscribers[id]?.pane, subscribers[id]?.grid != grid else { return }
        EndpointLog.log.debug("pane \(pane, privacy: .public): view \(grid.cols)x\(grid.rows)")
        subscribers[id]?.grid = grid
        reconsider()
    }

    func setPresence(_ id: UUID, _ presence: TerminalPresence) {
        guard subscribers[id]?.presence != presence || subscribers[id]?.toldPresence == false else { return }
        subscribers[id]?.presence = presence
        subscribers[id]?.toldPresence = true
        reconsider()
    }

    /// The pane's terminal let go, as a control stream's `release` does.
    func release(_ id: UUID) {
        subscribers[id]?.closed = .detached
        wake(id)
    }

    // MARK: The connection

    private func run(_ session: EndpointSession) async {
        do {
            try await session.run { [weak self] message in await self?.receive(message) }
            await end(.endOfStream(detail: ""))
        } catch {
            await end(Self.streamFailure(error))
        }
    }

    /// Ends every pane's terminal with `failure` and the connection with them.
    func end(_ failure: TerminalStreamFailure) async {
        guard self.failure == nil else { return }
        self.failure = failure
        for id in subscribers.keys { wake(id) }
        for waiter in snapshotWaiters { waiter.resume() }
        snapshotWaiters = []
        running?.cancel()
        lingering?.cancel()
        let session = session
        self.session = nil
        await session?.close()
        await context.ended(self)
    }

    static func streamFailure(_ error: any Error) -> TerminalStreamFailure {
        if let failure = error as? TerminalStreamFailure { return failure }
        return HerdrError.from(error).terminalStreamFailure
    }

    /// Waits for the first snapshot, which carries what requests need. Returns early if the connection ended.
    func untilSnapshot() async {
        guard !hasSnapshot, failure == nil else { return }
        await withCheckedContinuation { snapshotWaiters.append($0) }
    }
}

/// One pane's terminal on a viewer: what it wants, and what it was last shown.
struct EndpointSubscriber: Sendable {
    let pane: String
    var grid: EndpointGrid
    var presence = TerminalPresence.hidden
    /// Before the hub has said, a pane that is attaching counts as shown: it is attached because it is.
    var toldPresence = false
    var encoder = EndpointVTEncoder()
    var shown: EndpointFrame?
    var sequence: UInt64 = 0
    var dirty = false
    var closed: TerminalCloseReason?
    var saidClosed = false
    var clipboard: [Data] = []
    var waiter: CheckedContinuation<Void, Never>?

    var isShown: Bool { toldPresence ? presence.isVisible : true }

    /// The bytes that bring the pane's terminal from what it was shown to `content`. `nil` when nothing changed.
    mutating func draw(_ content: EndpointFrame) -> TerminalFrame? {
        guard content != shown else { return nil }
        let full = shown.map { $0.width != content.width || $0.height != content.height } ?? true
        var bytes = encoder.encode(content, after: full ? nil : shown)
        // Autowrap off, as herdr's client has its terminal: a full frame may follow a reset, and the cells rely on it.
        if full { bytes = EndpointVTEncoder.surfaceSetup + bytes }
        shown = content
        sequence += 1
        return TerminalFrame(seq: sequence, width: content.width, height: content.height, full: full, bytes: bytes)
    }
}

/// What a viewer last asked the server for.
struct EndpointAsked: Sendable {
    var size: EndpointGrid?
    var focused: Bool?
    var tabFocused = false
    var tabFocusing = false
    var layoutWish: String?
    var resizes: [ContinuousClock.Instant] = []
    var reconsidering = false
    var colors: TerminalColors?
    /// Grows each time a person starts looking at the tab again, which is this device taking it over.
    var lookedAtEpoch: UInt64 = 0
    var layoutInFlight = false
}
