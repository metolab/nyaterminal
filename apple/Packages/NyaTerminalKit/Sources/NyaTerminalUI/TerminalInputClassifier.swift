import Foundation

/// Classifies terminal writeback bytes emitted by `libghostty`'s `InMemoryTerminalSession.write`
/// callback into genuine user input vs. automatic terminal-emulator query responses / passive
/// reports (focus in/out, DA1/DA2/DA3, DSR/CPR, DECRQM, Kitty keyboard query replies, XTWINOPS /
/// Mode-2048 resize reports, OSC color/clipboard/7501 replies, DCS XTVERSION/XTGETTCAP/DECRQSS,
/// Kitty graphics APC replies, or no-button mouse-hover motion).
///
/// Mirror of `nyaterminald::osc::is_genuine_user_input` so passive observer devices never steal
/// Last-Input-Wins ownership or pollute PTY stdin with duplicate escape replies — even when
/// connected to older remote daemons.
public enum TerminalInputClassifier {
    public static func isGenuineUserInput(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        return data.withUnsafeBytes { raw -> Bool in
            let bytes = raw.bindMemory(to: UInt8.self)
            var pos = 0
            while pos < bytes.count {
                guard let next = consumeAutomaticReply(bytes, start: pos), next > pos else {
                    return true
                }
                pos = next
            }
            return false
        }
    }

    private static func consumeAutomaticReply(
        _ bytes: UnsafeBufferPointer<UInt8>,
        start: Int
    ) -> Int? {
        guard start + 1 < bytes.count, bytes[start] == 0x1B else { return nil }
        switch bytes[start + 1] {
        case 0x5B: // '[' CSI
            return consumeAutoCSI(bytes, bodyStart: start + 2)
        case 0x5D: // ']' OSC
            return consumeAutoOSC(bytes, bodyStart: start + 2)
        case 0x50: // 'P' DCS
            return consumeAutoDCS(bytes, bodyStart: start + 2)
        case 0x5F: // '_' APC
            return consumeAutoAPC(bytes, bodyStart: start + 2)
        default:
            return nil
        }
    }

    private static func consumeAutoCSI(
        _ bytes: UnsafeBufferPointer<UInt8>,
        bodyStart: Int
    ) -> Int? {
        var i = bodyStart
        while i < bytes.count, !(0x40...0x7E).contains(bytes[i]) {
            if bytes[i] < 0x20 || bytes[i] >= 0x7F { return nil }
            i += 1
        }
        guard i < bytes.count else { return nil }
        let finalByte = bytes[i]
        let bodyCount = i - bodyStart
        let next = i + 1

        func isDigitOrSemi(_ idx: Int) -> Bool {
            let b = bytes[idx]
            return (b >= 0x30 && b <= 0x39) || b == 0x3B
        }

        func allDigitsOrSemi(from lo: Int, to hi: Int) -> Bool {
            guard lo <= hi else { return false }
            var k = lo
            while k < hi {
                if !isDigitOrSemi(k) { return false }
                k += 1
            }
            return true
        }

        func hasPrefix(_ prefix: [UInt8]) -> Bool {
            guard bodyCount >= prefix.count else { return false }
            for idx in 0..<prefix.count where bytes[bodyStart + idx] != prefix[idx] {
                return false
            }
            return true
        }

        let isAuto: Bool
        switch finalByte {
        case 0x49, 0x4F: // 'I' (Focus In) / 'O' (Focus Out)
            isAuto = (bodyCount == 0)

        case 0x63: // 'c' DA1 (?...c), DA2 (>...c), DA3 (=...c)
            if bodyCount >= 1,
               bytes[bodyStart] == 0x3F || bytes[bodyStart] == 0x3E || bytes[bodyStart] == 0x3D {
                isAuto = allDigitsOrSemi(from: bodyStart + 1, to: i)
            } else {
                isAuto = false
            }

        case 0x6E: // 'n' DSR / Color-scheme DSR (CSI ... n / CSI ? ... n)
            let pStart = (bodyCount > 0 && bytes[bodyStart] == 0x3F) ? bodyStart + 1 : bodyStart
            isAuto = (i > pStart) && allDigitsOrSemi(from: pStart, to: i)

        case 0x52: // 'R' CPR / Extended CPR (CSI row;col R / CSI ? row;col R)
            let pStart = (bodyCount > 0 && bytes[bodyStart] == 0x3F) ? bodyStart + 1 : bodyStart
            var hasSemi = false
            var ok = i > pStart
            var k = pStart
            while k < i {
                if bytes[k] == 0x3B { hasSemi = true }
                else if bytes[k] < 0x30 || bytes[k] > 0x39 { ok = false; break }
                k += 1
            }
            isAuto = ok && hasSemi

        case 0x79: // 'y' DECRQM (CSI ... $ y / CSI ? ... $ y)
            if bodyCount >= 2, bytes[i - 1] == 0x24 /* '$' */ {
                let pStart = bytes[bodyStart] == 0x3F ? bodyStart + 1 : bodyStart
                isAuto = (i - 1 > pStart) && allDigitsOrSemi(from: pStart, to: i - 1)
            } else {
                isAuto = false
            }

        case 0x75: // 'u' Kitty keyboard protocol query reply (CSI ? flags u — user keys never have '?')
            if bodyCount >= 2, bytes[bodyStart] == 0x3F {
                isAuto = allDigitsOrSemi(from: bodyStart + 1, to: i)
            } else {
                isAuto = false
            }

        case 0x74: // 't' XTWINOPS / Mode 2048 in-band resize notifications & geometry reports
            let isSingleDigitReport = bodyCount == 1
                && (bytes[bodyStart] == 0x31 || bytes[bodyStart] == 0x32 || bytes[bodyStart] == 0x37)
            if isSingleDigitReport {
                isAuto = true
            } else {
                let matchedPrefix = hasPrefix([0x33, 0x3B])
                    || hasPrefix([0x34, 0x3B])
                    || hasPrefix([0x35, 0x3B])
                    || hasPrefix([0x36, 0x3B])
                    || hasPrefix([0x38, 0x3B])
                    || hasPrefix([0x39, 0x3B])
                    || hasPrefix([0x34, 0x38, 0x3B])
                if matchedPrefix {
                    var ok = true
                    var k = bodyStart
                    while k < i {
                        let b = bytes[k]
                        if !((b >= 0x30 && b <= 0x39) || b == 0x3B || b == 0x3A) {
                            ok = false
                            break
                        }
                        k += 1
                    }
                    isAuto = ok
                } else {
                    isAuto = false
                }
            }

        case 0x53: // 'S' XTSMGRAPHICS query reply (CSI ? Pi ; Ps [; Pv...] S — F4 never has '?')
            if bodyCount >= 2, bytes[bodyStart] == 0x3F {
                isAuto = allDigitsOrSemi(from: bodyStart + 1, to: i)
            } else {
                isAuto = false
            }

        case 0x4D, 0x6D: // 'M' / 'm' SGR mouse passive hover, legacy X10/UTF-8 ?1003h hover, & XTQMODKEYS (CSI > 4 ; n m)
            if finalByte == 0x4D, bodyCount == 0 {
                // Legacy X10 / UTF-8 (?1005h) passive hover (`CSI M Cb Cx Cy`):
                // Cb = 0x20 + button_bits; bit 5 (0x20) = motion, bits 0..1 (0x03) = no button,
                // bit 6 (0x40) = 0 (not scroll wheel).
                guard next < bytes.count else { return nil }
                let cb = bytes[next]
                guard cb >= 0x20, ((cb - 0x20) & 0x63) == 0x23 else { return nil }
                let coordStart = next + 1

                func decodeUTF8Coord(_ pos: Int) -> Int? {
                    guard pos < bytes.count else { return nil }
                    let b0 = bytes[pos]
                    if b0 >= 0x20 && b0 <= 0x7F {
                        return pos + 1
                    }
                    if b0 >= 0xC2 && b0 <= 0xDF,
                       pos + 1 < bytes.count,
                       bytes[pos + 1] >= 0x80 && bytes[pos + 1] <= 0xBF {
                        return pos + 2
                    }
                    return nil
                }

                if let afterCx = decodeUTF8Coord(coordStart),
                   let afterCy = decodeUTF8Coord(afterCx),
                   afterCy == bytes.count || bytes[afterCy] == 0x1B {
                    return afterCy
                }
                if coordStart + 1 < bytes.count,
                   bytes[coordStart] >= 0x20,
                   bytes[coordStart + 1] >= 0x20 {
                    return coordStart + 2
                }
                return nil
            } else if finalByte == 0x6D, bodyCount >= 2, bytes[bodyStart] == 0x3E /* '>' */ {
                isAuto = allDigitsOrSemi(from: bodyStart + 1, to: i)
            } else if bodyCount >= 2, bytes[bodyStart] == 0x3C /* '<' */ {
                var cb: UInt32 = 0
                var digits = 0
                var k = bodyStart + 1
                while k < i, bytes[k] != 0x3B {
                    let b = bytes[k]
                    guard b >= 0x30 && b <= 0x39 else {
                        digits = 0
                        break
                    }
                    cb = cb &* 10 &+ UInt32(b - 0x30)
                    digits += 1
                    k += 1
                }
                isAuto = (digits > 0) && ((cb & 0x23) == 0x23)
            } else {
                isAuto = false
            }

        default:
            isAuto = false
        }

        return isAuto ? next : nil
    }

    private static func findOSCEnd(
        _ bytes: UnsafeBufferPointer<UInt8>,
        start: Int
    ) -> (bodyEnd: Int, next: Int)? {
        var i = start
        while i < bytes.count {
            if bytes[i] == 0x07 {
                return (i, i + 1)
            }
            if bytes[i] == 0x1B, i + 1 < bytes.count, bytes[i + 1] == 0x5C {
                return (i, i + 2)
            }
            i += 1
        }
        return nil
    }

    private static func findSTEnd(
        _ bytes: UnsafeBufferPointer<UInt8>,
        start: Int
    ) -> (bodyEnd: Int, next: Int)? {
        var i = start
        while i + 1 < bytes.count {
            if bytes[i] == 0x1B, bytes[i + 1] == 0x5C {
                return (i, i + 2)
            }
            i += 1
        }
        return nil
    }

    private static func sliceStartsWith(
        _ bytes: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int,
        prefix: [UInt8]
    ) -> Bool {
        guard end - start >= prefix.count else { return false }
        for idx in 0..<prefix.count where bytes[start + idx] != prefix[idx] {
            return false
        }
        return true
    }

    private static func consumeAutoOSC(
        _ bytes: UnsafeBufferPointer<UInt8>,
        bodyStart: Int
    ) -> Int? {
        guard let (end, next) = findOSCEnd(bytes, start: bodyStart) else { return nil }
        let autoPrefixes: [[UInt8]] = [
            Array("4;".utf8),
            Array("10;".utf8),
            Array("11;".utf8),
            Array("12;".utf8),
            Array("17;".utf8),
            Array("19;".utf8),
            Array("21;".utf8),
            Array("52;".utf8),
            Array("104;".utf8),
            Array("5522;".utf8),
            Array("7501;".utf8),
        ]
        for p in autoPrefixes where sliceStartsWith(bytes, start: bodyStart, end: end, prefix: p) {
            return next
        }
        return nil
    }

    private static func consumeAutoDCS(
        _ bytes: UnsafeBufferPointer<UInt8>,
        bodyStart: Int
    ) -> Int? {
        guard let (end, next) = findSTEnd(bytes, start: bodyStart) else { return nil }
        let autoPrefixes: [[UInt8]] = [
            Array(">|".utf8),
            Array("1+r".utf8),
            Array("0+r".utf8),
            Array("1$r".utf8),
            Array("0$r".utf8),
            Array("!|".utf8),
        ]
        for p in autoPrefixes where sliceStartsWith(bytes, start: bodyStart, end: end, prefix: p) {
            return next
        }
        return nil
    }

    private static func consumeAutoAPC(
        _ bytes: UnsafeBufferPointer<UInt8>,
        bodyStart: Int
    ) -> Int? {
        guard let (end, next) = findSTEnd(bytes, start: bodyStart) else { return nil }
        return sliceStartsWith(bytes, start: bodyStart, end: end, prefix: [0x47 /* 'G' */]) ? next : nil
    }
}

/// Pure state machine governing interaction-driven multi-device terminal ownership claims.
///
/// Invariants:
/// 1. Passive opens, background reconnects, and remote window-close fallbacks never steal control.
/// 2. Explicit user interactions (clicking/tapping a terminal, clicking/switching windows, or
///    returning to an active terminal window/app) immediately claim control (`takeControl: true`)
///    using the view's real measured viewport.
/// 3. If a claim arrives before the first real viewport measurement or stream attach finishes, it
///    is deferred until BOTH real dimensions and the stream token are ready so dummy fallback
///    dimensions never flash onto the remote PTY.
/// 4. Claims on a session that is already the confirmed controller with matching dimensions are
///    no-ops, and rapid duplicate events (e.g. `didBecomeKey` + `mouseDown`) coalesce into one RPC.
/// 5. If an interaction claim happens right before a transient reconnect (e.g. waking iOS from
///    background while viewing a terminal), the reconnect within `reconnectCarryWindow` preserves
///    `takeControl: true`, while idle background reconnects remain strictly passive.
public struct TerminalControlClaimState: Sendable {
    public struct Dimensions: Equatable, Sendable {
        public let cols: UInt16
        public let rows: UInt16

        public init(cols: UInt16, rows: UInt16) {
            self.cols = cols
            self.rows = rows
        }
    }

    public enum ClaimAction: Equatable, Sendable {
        case none
        case sendResize(cols: UInt16, rows: UInt16, takeControl: Bool)
    }

    public static let dedupeInterval: TimeInterval = 0.2
    public static let reconnectCarryWindow: TimeInterval = 5.0

    public private(set) var isConfirmedController: Bool = false
    public private(set) var isActiveInUI: Bool = true
    public private(set) var hasMeasuredViewport: Bool = false
    public private(set) var localDims: Dimensions = Dimensions(cols: 100, rows: 30)
    public private(set) var remoteDims: Dimensions = Dimensions(cols: 0, rows: 0)
    public private(set) var lastSentDims: Dimensions = Dimensions(cols: 0, rows: 0)
    public private(set) var isAttached: Bool = false
    public private(set) var pendingTakeControl: Bool = false

    private var unconfirmedClaimDeadline: Date?
    private var lastClaimSentAt: Date?
    private var lastClaimSentDims: Dimensions?

    public init() {}

    /// Records an explicit user interaction (click, tap, window switch, foreground return).
    /// Pass `confirmedControllerOverride` when reading a thread-safe controller flag updated
    /// synchronously on the fast-path pump thread.
    public mutating func requestClaim(
        confirmedControllerOverride: Bool? = nil,
        now: Date = Date()
    ) -> ClaimAction {
        guard isActiveInUI else { return .none }

        let confirmed = confirmedControllerOverride ?? isConfirmedController
        if !confirmed && isConfirmedController {
            isConfirmedController = false
            lastClaimSentAt = nil
            lastClaimSentDims = nil
        }

        if confirmed,
           hasMeasuredViewport,
           remoteDims == localDims,
           !pendingTakeControl {
            // Refresh the carry deadline (0 RPC) so explicitly focusing a window after wake
            // whose local state still believes it owns a secretly dead socket preserves
            // `takeControl: true` if reconnect happens within `reconnectCarryWindow`.
            unconfirmedClaimDeadline = now.addingTimeInterval(Self.reconnectCarryWindow)
            return .none
        }

        guard hasMeasuredViewport, isAttached else {
            pendingTakeControl = true
            unconfirmedClaimDeadline = now.addingTimeInterval(Self.reconnectCarryWindow)
            return .none
        }

        if let lastAt = lastClaimSentAt,
           now.timeIntervalSince(lastAt) < Self.dedupeInterval,
           lastClaimSentDims == localDims {
            return .none
        }

        pendingTakeControl = false
        unconfirmedClaimDeadline = now.addingTimeInterval(Self.reconnectCarryWindow)
        lastClaimSentAt = now
        lastClaimSentDims = localDims
        lastSentDims = localDims
        return .sendResize(cols: localDims.cols, rows: localDims.rows, takeControl: true)
    }

    /// Computes `(cols, rows, takeControl)` when starting `attachTerminal`.
    /// Only takes control on attach when real measured dimensions are already available.
    public mutating func beginAttach(
        now: Date = Date()
    ) -> (cols: UInt16, rows: UInt16, takeControl: Bool) {
        isConfirmedController = false
        isAttached = false
        let dims = hasMeasuredViewport ? localDims : Dimensions(cols: 100, rows: 30)
        let shouldTake = hasMeasuredViewport && pendingTakeControl
        if shouldTake {
            pendingTakeControl = false
            unconfirmedClaimDeadline = now.addingTimeInterval(Self.reconnectCarryWindow)
            lastClaimSentAt = now
            lastClaimSentDims = dims
        }
        return (dims.cols, dims.rows, shouldTake)
    }

    /// Called once `attachTerminal` succeeds. Returns an immediate follow-up resize if a claim
    /// became pending or the real viewport settled while `attachTerminal` was in flight.
    public mutating func completeAttach(
        attachCols: UInt16,
        attachRows: UInt16,
        now: Date = Date()
    ) -> ClaimAction {
        isAttached = true
        lastSentDims = Dimensions(cols: attachCols, rows: attachRows)

        guard hasMeasuredViewport else {
            return .none
        }

        if pendingTakeControl {
            pendingTakeControl = false
            unconfirmedClaimDeadline = now.addingTimeInterval(Self.reconnectCarryWindow)
            lastClaimSentAt = now
            lastClaimSentDims = localDims
            lastSentDims = localDims
            return .sendResize(cols: localDims.cols, rows: localDims.rows, takeControl: true)
        }

        if localDims.cols != attachCols || localDims.rows != attachRows {
            lastSentDims = localDims
            return .sendResize(cols: localDims.cols, rows: localDims.rows, takeControl: false)
        }

        return .none
    }

    /// Updates local measured viewport dimensions. If a deferred claim was waiting for real
    /// dimensions on an already-attached stream, emits an immediate `takeControl: true` resize.
    public mutating func recordLocalViewport(
        cols: UInt16,
        rows: UInt16,
        now: Date = Date()
    ) -> ClaimAction {
        localDims = Dimensions(cols: cols, rows: rows)
        hasMeasuredViewport = true

        guard isAttached, pendingTakeControl else {
            return .none
        }

        pendingTakeControl = false
        unconfirmedClaimDeadline = now.addingTimeInterval(Self.reconnectCarryWindow)
        lastClaimSentAt = now
        lastClaimSentDims = localDims
        lastSentDims = localDims
        return .sendResize(cols: cols, rows: rows, takeControl: true)
    }

    /// Evaluates whether a debounced passive resize should be sent.
    public mutating func consumeDebouncedPassiveResize(cols: UInt16, rows: UInt16) -> ClaimAction {
        guard isAttached, isActiveInUI else { return .none }
        let target = Dimensions(cols: cols, rows: rows)
        guard target != lastSentDims else { return .none }
        lastSentDims = target
        return .sendResize(cols: cols, rows: rows, takeControl: false)
    }

    /// Ensures the daemon has our latest passive viewport before sending genuine user input.
    public mutating func syncBeforeUserInput() -> ClaimAction {
        guard isAttached, hasMeasuredViewport, localDims != lastSentDims else { return .none }
        lastSentDims = localDims
        return .sendResize(cols: localDims.cols, rows: localDims.rows, takeControl: false)
    }

    /// Updates authoritative remote PTY state from `TerminalSnapshot` / `TerminalResizeMarker`.
    public mutating func recordRemoteResize(
        cols: UInt16,
        rows: UInt16,
        isSelfController: Bool
    ) {
        let wasConfirmed = isConfirmedController
        remoteDims = Dimensions(cols: cols, rows: rows)
        isConfirmedController = isSelfController
        if isSelfController {
            unconfirmedClaimDeadline = nil
        } else {
            if wasConfirmed {
                // Lost control to another device on a live stream: clear any carry deadline so
                // a subsequent transient reconnect never steals control back.
                unconfirmedClaimDeadline = nil
            }
            lastClaimSentAt = nil
            lastClaimSentDims = nil
        }
    }

    /// Updates whether this session is currently active/visible in the UI.
    public mutating func setActiveInUI(_ active: Bool) {
        isActiveInUI = active
        if !active {
            pendingTakeControl = false
            unconfirmedClaimDeadline = nil
        }
    }

    /// Prepares state for a reattach (background reconnect or explicit Retry).
    /// Idle background reconnects remain strictly passive; a fresh unconfirmed claim on an
    /// active session (e.g. clicking a Mac window whose previous socket died during sleep) is preserved.
    public mutating func prepareReattach(explicitClaim: Bool, now: Date = Date()) {
        let hasFreshClaim = unconfirmedClaimDeadline.map { $0 > now } ?? false
        let preserve = isActiveInUI && (explicitClaim || pendingTakeControl || hasFreshClaim)
        resetOnDetach()
        if preserve {
            pendingTakeControl = true
            unconfirmedClaimDeadline = now.addingTimeInterval(Self.reconnectCarryWindow)
        }
    }

    /// Resets transient connection and claim state on detach.
    public mutating func resetOnDetach() {
        isAttached = false
        isConfirmedController = false
        pendingTakeControl = false
        unconfirmedClaimDeadline = nil
        lastClaimSentAt = nil
        lastClaimSentDims = nil
    }

    /// Marks the stream unexpectedly disconnected without clearing any pending or recently armed
    /// interaction claim (`pendingTakeControl` / `unconfirmedClaimDeadline`) so an immediate
    /// reconnect within `reconnectCarryWindow` still carries `takeControl: true`.
    public mutating func markDisconnected() {
        isAttached = false
        isConfirmedController = false
        lastClaimSentAt = nil
        lastClaimSentDims = nil
    }

    /// Rolls back optimistic send/claim bookkeeping when a `resizeTerminal` RPC fails (or is
    /// skipped while suspended) so subsequent resizes or claims are not suppressed by stale dedupe.
    public mutating func rollbackFailedSend(cols: UInt16, rows: UInt16, wasClaim: Bool) {
        let failedDims = Dimensions(cols: cols, rows: rows)
        if lastSentDims == failedDims {
            lastSentDims = Dimensions(cols: 0, rows: 0)
        }
        if wasClaim {
            lastClaimSentAt = nil
            lastClaimSentDims = nil
        }
    }

    /// Records an explicit user-driven viewport resize (such as macOS live resize, fullscreen
    /// transition, or column divider commit) and claims PTY control with the updated dimensions
    /// when this session is active in the UI and attached.
    public mutating func requestExplicitResizeClaim(
        cols: UInt16,
        rows: UInt16,
        now: Date = Date()
    ) -> ClaimAction {
        let target = Dimensions(cols: cols, rows: rows)
        localDims = target
        hasMeasuredViewport = true

        guard isActiveInUI else { return .none }

        guard isAttached else {
            pendingTakeControl = true
            unconfirmedClaimDeadline = now.addingTimeInterval(Self.reconnectCarryWindow)
            return .none
        }

        if isConfirmedController,
           remoteDims == target,
           lastSentDims == target,
           !pendingTakeControl {
            unconfirmedClaimDeadline = now.addingTimeInterval(Self.reconnectCarryWindow)
            return .none
        }

        if let lastAt = lastClaimSentAt,
           now.timeIntervalSince(lastAt) < Self.dedupeInterval,
           lastClaimSentDims == target {
            return .none
        }

        pendingTakeControl = false
        unconfirmedClaimDeadline = now.addingTimeInterval(Self.reconnectCarryWindow)
        lastClaimSentAt = now
        lastClaimSentDims = target
        lastSentDims = target
        return .sendResize(cols: cols, rows: rows, takeControl: true)
    }
}

/// Pure state machine that preserves a user's scrolled-up scrollback offset across fallback
/// full-snapshot resyncs (`\x1bc` RIS + scrollback replay) when delta fast-resume is unavailable
/// (for example after >4 MiB ring buffer overflow or daemon restart).
///
/// Invariants:
/// 1. The very first cold snapshot on a brand-new session stays at the bottom (returns `nil`).
/// 2. Live delta chunks (`isSnapshot == false`) never trigger scroll restoration (Ghostty already
///    keeps the user's scrolled-up viewport pinned).
/// 3. When a subsequent snapshot (`isSnapshot == true`) arrives while the user is scrolled up
///    (`distanceFromBottom > 0`), `distanceFromBottom` is latched before RIS wipes the screen and
///    intermediate RIS scrollbar updates do not erase it.
/// 4. Once Ghostty finishes draining the snapshot, `consumeRestoreTargetRow` maps the preserved
///    distance from bottom onto the new scrollback total (`max(0, newMaxOffset - dist)`).
/// 5. Explicit user scrolling, touching, or typing cancels any pending automatic restore so we
///    never fight user input.
public struct TerminalScrollPreservationState: Sendable {
    public private(set) var hasCompletedInitialSnapshot: Bool = false
    public private(set) var lastTotal: UInt64 = 0
    public private(set) var lastOffset: UInt64 = 0
    public private(set) var lastLen: UInt64 = 0
    public private(set) var distanceFromBottom: UInt64 = 0
    public private(set) var pendingRestoreDistanceFromBottom: UInt64?
    public private(set) var snapshotGeneration: UInt64 = 0
    public private(set) var isAwaitingSnapshotDrain: Bool = false

    public init() {}

    public mutating func recordScrollbar(total: UInt64, offset: UInt64, len: UInt64) {
        lastTotal = total
        lastOffset = offset
        lastLen = len
        guard !isAwaitingSnapshotDrain else { return }
        let maxOffset = total > len ? total - len : 0
        distanceFromBottom = maxOffset > offset ? maxOffset - offset : 0
    }

    public mutating func beginIncomingBytes(isSnapshot: Bool) -> UInt64? {
        guard isSnapshot else { return nil }
        if !hasCompletedInitialSnapshot {
            hasCompletedInitialSnapshot = true
            return nil
        }
        snapshotGeneration &+= 1
        let dist = pendingRestoreDistanceFromBottom ?? distanceFromBottom
        guard dist > 0 else {
            pendingRestoreDistanceFromBottom = nil
            isAwaitingSnapshotDrain = false
            return nil
        }
        pendingRestoreDistanceFromBottom = dist
        isAwaitingSnapshotDrain = true
        return snapshotGeneration
    }

    public mutating func consumeRestoreTargetRow(forGeneration generation: UInt64) -> UInt64? {
        guard generation == snapshotGeneration else { return nil }
        isAwaitingSnapshotDrain = false
        guard let restoreDist = pendingRestoreDistanceFromBottom else { return nil }
        pendingRestoreDistanceFromBottom = nil
        let maxOffset = lastTotal > lastLen ? lastTotal - lastLen : 0
        guard maxOffset > 0 else {
            distanceFromBottom = 0
            return nil
        }
        let targetRow = maxOffset > restoreDist ? maxOffset - restoreDist : 0
        distanceFromBottom = maxOffset - targetRow
        return targetRow
    }

    /// Computes the target restore row without discarding `pendingRestoreDistanceFromBottom` until
    /// `commitRestoreApplied(forGeneration:targetRow:)` confirms `scrollToRow` succeeded.
    /// If `scrollToRow` returns `false` (for example while the surface is offscreen/unmounted),
    /// `pendingRestoreDistanceFromBottom` stays latched for retry on next scrollbar/mount update.
    public mutating func peekRestoreTargetRow(forGeneration generation: UInt64? = nil) -> (generation: UInt64, targetRow: UInt64)? {
        if let generation, generation != snapshotGeneration {
            return nil
        }
        guard let restoreDist = pendingRestoreDistanceFromBottom else { return nil }
        let maxOffset = lastTotal > lastLen ? lastTotal - lastLen : 0
        guard maxOffset > 0 else { return nil }
        let targetRow = maxOffset > restoreDist ? maxOffset - restoreDist : 0
        return (snapshotGeneration, targetRow)
    }

    public mutating func commitRestoreApplied(forGeneration generation: UInt64, targetRow: UInt64) {
        guard generation == snapshotGeneration else { return }
        isAwaitingSnapshotDrain = false
        pendingRestoreDistanceFromBottom = nil
        let maxOffset = lastTotal > lastLen ? lastTotal - lastLen : 0
        distanceFromBottom = maxOffset > targetRow ? maxOffset - targetRow : 0
    }

    public mutating func finishSnapshotDrainWithoutClearingPending(forGeneration generation: UInt64) {
        guard generation == snapshotGeneration else { return }
        isAwaitingSnapshotDrain = false
    }

    public mutating func cancelPendingRestore() {
        pendingRestoreDistanceFromBottom = nil
        isAwaitingSnapshotDrain = false
    }

    public mutating func reset() {
        hasCompletedInitialSnapshot = false
        lastTotal = 0
        lastOffset = 0
        lastLen = 0
        distanceFromBottom = 0
        pendingRestoreDistanceFromBottom = nil
        isAwaitingSnapshotDrain = false
    }
}
