import DesignSystem
import Domain
import Foundation
import HostLink
import MachineRuntime
import Observation
import TerminalBackend
import Transfers

/// One pane's terminal: its surface, its stream, and what it says about them. A state machine whose inputs are what the
/// hub decides, what the machine does, and how the last attach ended. See `ReattachPolicy` for the rules.
@MainActor
@Observable
public final class TerminalPaneSession {
    public let key: TerminalPaneKey
    public private(set) var status: TerminalPaneStatus = .starting {
        didSet { syncInput() }
    }
    /// `nil` until the server has said.
    public private(set) var scroll: PaneScroll?
    /// The last time a keystroke could not be queued, for saying so.
    public internal(set) var droppedInput = false
    /// Files or an image on their way to the machine, or why they did not make it.
    public internal(set) var attachmentActivity: PasteAttachmentActivity?
    /// What is written in the input box for this pane and not sent yet. One per pane, so that going to another keeps it.
    public var draft = ""
    /// Counts the times a person asked for the input box from the surface, for the box to take the keyboard.
    public internal(set) var composeRequests = 0
    /// Whether the surface has the keyboard, so that keys go straight to the terminal.
    public internal(set) var surfaceHasKeyboard = false { didSet { keysMoved(from: oldValue) } }

    @ObservationIgnored private let dependencies: Dependencies
    @ObservationIgnored let router = TerminalInputRouter()
    @ObservationIgnored private lazy var resizer = GridResizer(
        debounce: dependencies.limits.resizeDebounce,
        send: { [weak self] in self?.router.sendControl(.resize(cols: $0.columns, rows: $0.rows)) },
        settledChanged: { [weak self] in self?.evaluate() }
    )
    @ObservationIgnored private let runner: AttachRunner
    @ObservationIgnored private var retryTimer: Task<Void, Never>?
    @ObservationIgnored private(set) var pane: Pane?
    @ObservationIgnored private var isPlanned = false
    @ObservationIgnored private var isVisible = false
    @ObservationIgnored private var machineOnline = false
    @ObservationIgnored private var machineEpoch: UInt64 = 0
    /// Whether the pane is on this Mac's own herdr, from the hub. See `programTakesPlainDrags`.
    @ObservationIgnored var machineIsLocal = false
    @ObservationIgnored private var waitingForEpochAfter: UInt64?
    /// The online count when the current attach started. What it ended by belongs to that connection.
    @ObservationIgnored private var attachEpoch: UInt64?
    @ObservationIgnored private var isHeld = false
    @ObservationIgnored private var attempts = 0
    @ObservationIgnored var isLive = true
    @ObservationIgnored private var lastGapResync: ContinuousClock.Instant?
    @ObservationIgnored private var attachedTarget: String?
    @ObservationIgnored private var renderer: (any TerminalRendering)?
    @ObservationIgnored private var presence = TerminalPresence.hidden
    @ObservationIgnored private var isClosed = false
    @ObservationIgnored private let frames = TerminalFrameObserver()
    /// Whether clicks can reach the application, and the notice when they cannot.
    public let mouse: TerminalMouseGate
    @ObservationIgnored var attachmentTask: Task<Void, Never>?
    @ObservationIgnored var attachmentToken: UUID?
    var pasteUploader: (any PasteUploading)? { dependencies.pasteUploader }

    struct Dependencies {
        let access: @Sendable (MachineID) async throws -> TerminalAccess
        let makeRenderer: @MainActor (TerminalRendererEvents) -> any TerminalRendering
        let limits: TerminalLimits
        let openURL: @MainActor (URL) -> Void
        /// A path followed in the pane, for Files on its machine.
        let openPath: @MainActor (TerminalPathRequest) -> Void
        let fontSizeChanged: @MainActor (Float) -> Void
        let focusGained: @MainActor (TerminalPaneKey) -> Void
        /// Told while the surface has the keys, as the input box tells it while it has them.
        let heightHold: HeightHold
        /// A stream ended, or stopped being wanted: a slot may be free.
        let slotMayHaveChanged: @MainActor (TerminalPaneKey) -> Void
        var pasteUploader: (any PasteUploading)?
        /// Where a program's OSC 52 copy goes: the system's pasteboard.
        var copy: @MainActor (String) -> Void = { Clipboard.copy($0) }
    }

    init(key: TerminalPaneKey, dependencies: Dependencies) {
        self.key = key
        self.dependencies = dependencies
        mouse = TerminalMouseGate(duration: dependencies.limits.mouseNoticeDuration)
        runner = AttachRunner(releaseTimeout: dependencies.limits.releaseTimeout)
    }

    // MARK: The surface

    /// The surface, made on first use and again after the hub evicted it.
    func ensureRenderer() -> any TerminalRendering {
        if let renderer { return renderer }
        let made = dependencies.makeRenderer(makeEvents())
        renderer = made
        return made
    }

    var hasRenderer: Bool { renderer != nil }

    /// The surface as a view. It carries the pane's id as its identifier, which is how automation finds it to click on.
    func surfaceView(named name: String) -> NyaPlatformView {
        let view = ensureRenderer().platformView
        view.nyaIdentifier = name
        view.nyaAccessibilityLabel = L10n.text("terminal.accessibilityLabel")
        return view
    }

    /// Whether it wants a stream at all. A pane waiting for a person must not keep a slot from one that could use it.
    var claimsSlot: Bool { !isHeld }

    /// Gives the surface up to save memory. Only for a pane with no stream.
    func dropRenderer() {
        guard !runner.isRunning else { return }
        renderer = nil
        surfaceHasKeyboard = false
    }

    /// What the screen says now. For tests and automation, and for finding a link under a finger.
    public func viewportText() -> String? { renderer?.viewportText() }
    /// Every frame as it arrives, on the reader's task. For measuring.
    public var backlogPauses: Int { frames.backlogPauses }
    public func observeFrames(_ observer: (@Sendable (TerminalFrame) -> Void)?) { frames.set(observer) }
    public func waitUntilParsed() { renderer?.waitUntilParsed() }
    public var currentGrid: TerminalGrid? { resizer.latest }
    /// How many times its surface's size changed: what a tab shown again must not change.
    public var gridChanges: Int { resizer.changes }
    public var hasStream: Bool { runner.isRunning }
    var currentFontSize: Float? { renderer?.fontSize }

    @discardableResult
    public func focus() -> Bool { renderer?.focus() ?? false }

    // MARK: What the hub says

    func update(pane: Pane, isLive: Bool) {
        let previousTarget = target
        self.pane = pane
        self.isLive = isLive
        syncInput()
        if scroll == nil { scroll = pane.scroll }
        guard target != previousTarget else { return }
        // Another terminal behind the same pane, as after a server restart. The old answer no longer applies.
        if status == .paneClosed || status == .processExited { clearHold() }
        if attachedTarget != nil, attachedTarget != target { runner.cancel() }
        evaluate()
    }

    func setPlanned(_ planned: Bool, isVisible: Bool) {
        self.isVisible = isVisible
        renderer?.setVisible(isVisible)
        isPlanned = planned
        evaluate()
    }

    /// - Parameter epoch: changes each time the machine comes online, so that a wait for "the machine came back" cannot miss
    ///   it, however quickly it happened. Different, not larger: a host whose settings changed has a new runtime counting anew.
    func machineChanged(online: Bool, epoch: UInt64) {
        machineOnline = online
        machineEpoch = epoch
        if let waiting = waitingForEpochAfter, epoch != waiting {
            waitingForEpochAfter = nil
            attempts = 0
        }
        evaluate()
    }

    /// A person's answer to `takenOver`, `failed` or anything else that waits. The caller also made it the newest claim.
    public func reattach() {
        clearHold()
        waitingForEpochAfter = nil
        cancelRetry()
        evaluate()
    }

    /// Ends the stream and waits for it. The session is not used after this.
    func close() async {
        isClosed = true
        attachmentTask?.cancel()
        cancelRetry()
        renderer = nil
        resizer.cancel()
        mouse.dismiss()
        router.route(to: nil)
        await runner.finish()
    }

    /// Where the pane is for the person, told to the stream whenever it changes and at each attach.
    func setPresence(_ presence: TerminalPresence) {
        guard presence != self.presence else { return }
        self.presence = presence
        router.sendControl(.presence(presence))
    }

    // MARK: The state machine

    private var target: String? {
        guard let pane else { return nil }
        return pane.terminalID?.rawValue ?? pane.id.rawValue
    }

    private func clearHold() {
        isHeld = false
        attempts = 0
    }

    private func cancelRetry() {
        retryTimer?.cancel()
        retryTimer = nil
    }

    /// The one place that starts or stops things. Safe to call whenever anything changed.
    private func evaluate() {
        guard !isClosed else { return }
        if runner.isRunning {
            if !isPlanned { runner.release() }
            return
        }
        guard !isHeld else { return }
        guard machineOnline, waitingForEpochAfter == nil else {
            if waitingForEpochAfter != nil, status == .serverStopped { return }
            setIdleStatus(machineOnline ? status : .offline)
            return
        }
        guard isPlanned else {
            setIdleStatus(isVisible ? .waitingForSlot : .parked)
            return
        }
        guard retryTimer == nil, let grid = resizer.settled, target != nil else {
            if retryTimer == nil { setIdleStatus(.starting) }
            return
        }
        startAttach(grid: grid)
    }

    private func setIdleStatus(_ next: TerminalPaneStatus) {
        if status != next { status = next }
    }

    private func startAttach(grid: TerminalGrid) {
        guard let target, let pane else { return }
        let outbox = TerminalOutbox(byteLimit: dependencies.limits.outboxByteLimit)
        router.route(to: outbox)
        outbox.add(.presence(presence))
        resizer.attached(with: grid)
        attachedTarget = target
        attachEpoch = machineEpoch
        status = attempts == 0 ? .connecting : .reconnecting(attempt: attempts)
        let id = UUID()
        let attachment = TerminalAttachment(
            machine: key.machine, access: dependencies.access, pane: pane.id, target: target, grid: grid,
            feed: ensureRenderer().feed, outbox: outbox, limits: dependencies.limits,
            tolerateGapsUntil: lastGapResync.map { $0.advanced(by: dependencies.limits.gapResyncInterval) } ?? .now,
            onEvent: { [weak self] event in await self?.received(event, id: id) },
            frameObserver: frames
        )
        runner.start(attachment, id: id, outbox: outbox) { [weak self] end, wasReleasing in
            self?.attachEnded(end, wasReleasing: wasReleasing, droppedInput: outbox.droppedInputBytes > 0)
        }
    }

    private func received(_ event: TerminalAttachmentEvent, id: UUID) {
        guard runner.isCurrent(id) else { return }
        switch event {
        case .connected(let server):
            mouse.attached(to: server)
        case .firstFrame:
            attempts = 0
            status = .live
        case .scroll(let position):
            scroll = position
        case .clipboard(let text):
            dependencies.copy(text)
        }
    }

    private func attachEnded(_ end: TerminalEnd, wasReleasing: Bool, droppedInput: Bool) {
        router.route(to: nil)
        resizer.detached()
        mouse.detached()
        attachedTarget = nil
        if droppedInput { self.droppedInput = true }
        guard !isClosed else { return }
        if wasReleasing {
            status = .parked
        } else {
            apply(end)
        }
        evaluate()
        dependencies.slotMayHaveChanged(key)
    }

    private func apply(_ end: TerminalEnd) {
        attempts += 1
        if case .gap = end { lastGapResync = .now }
        let policy = ReattachPolicy(limits: dependencies.limits)
        switch policy.decide(end, attempt: attempts, machineOnline: machineOnline) {
        case .retry(let delay, let next):
            status = next
            scheduleRetry(after: delay)
        case .waitForMachine(let next):
            status = next
            // After the connection the stream was on. If the machine is already past it, that is the comeback, seen early.
            let ended = attachEpoch ?? machineEpoch
            waitingForEpochAfter = ended == machineEpoch ? ended : nil
            if case .offline = next, !machineOnline { waitingForEpochAfter = nil }
        case .hold(let next):
            status = next
            isHeld = true
        }
    }

    private func scheduleRetry(after delay: Duration) {
        cancelRetry()
        retryTimer = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.retryTimer = nil
            self?.evaluate()
        }
    }
}

// MARK: For the input box

/// In this file, so that it still sees what is private.
extension TerminalPaneSession {
    /// The keyboard to the terminal itself, a software keyboard included, as a tap on it does.
    @discardableResult
    public func focusForTyping() -> Bool { renderer?.focusForTyping() ?? false }

    var returnDelay: Duration { dependencies.limits.composeReturnDelay }

    /// The hold is told while the surface has the keys, as the input box tells it while it has them.
    func keysMoved(from old: Bool) {
        guard surfaceHasKeyboard != old else { return }
        if surfaceHasKeyboard { dependencies.heightHold.began(key) } else { dependencies.heightHold.ended(key) }
    }
}

// MARK: What the surface reports

/// Out of the class's body, which is long enough, and in this file, so that it still sees what is private.
private extension TerminalPaneSession {
    private func makeEvents() -> TerminalRendererEvents {
        var events = TerminalRendererEvents()
        let router = router
        events.onInput = { router.sendInput(.input($0)) }
        events.onGrid = { [weak self] grid in
            Task { @MainActor in self?.viewReported(grid) }
        }
        events.onScroll = { [weak self] direction, lines, cell in
            self?.send(.scroll(direction, lines: lines, cell: cell))
        }
        events.onPointer = { [weak self] event in self?.forward(event) }
        events.programTakesPlainDrags = { [weak self] in self?.programTakesPlainDrags ?? false }
        events.onPaste = { [weak self] text in self?.paste(text) }
        events.onPasteAttachments = { [weak self] items in self?.pasteAttachments(items) }
        let dependencies = dependencies
        let key = key
        events.onOpenURL = { dependencies.openURL($0) }
        // A relative path is from where the program is, which is the foreground process's directory when herdr knows it.
        events.onOpenPath = { [weak self] link in
            let directory = self?.pane.flatMap { $0.foregroundCWD ?? $0.cwd }
            dependencies.openPath(TerminalPathRequest(machine: key.machine, link: link, directory: directory))
        }
        events.onFocus = { [weak self] in
            self?.surfaceHasKeyboard = true
            dependencies.focusGained(key)
        }
        events.onSelect = { dependencies.focusGained(key) }
        events.onBlur = { [weak self] in self?.surfaceHasKeyboard = false }
        events.onCompose = { [weak self] in self?.composeRequests += 1 }
        events.onFontSize = { dependencies.fontSizeChanged($0) }
        return events
    }

    private func viewReported(_ grid: TerminalGrid) {
        resizer.viewReported(grid)
    }
}
