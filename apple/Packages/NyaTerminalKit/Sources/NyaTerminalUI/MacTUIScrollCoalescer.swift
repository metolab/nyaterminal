#if canImport(AppKit)
import CoreGraphics
import Foundation

/// Frame-paces high-frequency macOS trackpad (`hasPreciseScrollingDeltas`) scroll events
/// when the terminal is in mouse-reporting or alt-screen TUI mode (`!isSmoothScrollAvailable`),
/// so 120–144 Hz trackpad gestures don't flood remote fullscreen TUIs with dozens of queued
/// full-screen redraws per second while preserving 0 ms gesture-start latency and 100% of
/// accumulated scroll travel.
public struct MacTUIScrollCoalescer: Sendable {
    public enum Action: Equatable, Sendable {
        /// Forward the original `NSEvent` immediately without coalescing.
        case passThrough
        /// Flush accumulated + current deltas immediately (combined into a single scroll step).
        case flushImmediate(deltaX: CGFloat, deltaY: CGFloat)
        /// Delta accumulated; caller should ensure a trailing flush timer is scheduled after `flushDelay`.
        case buffered(flushDelay: TimeInterval)
    }

    public let interval: TimeInterval
    private var lastFlushTime: CFTimeInterval = -.infinity
    private var pendingDeltaX: CGFloat = 0
    private var pendingDeltaY: CGFloat = 0
    public private(set) var hasPending: Bool = false

    public init(interval: TimeInterval = 1.0 / 60.0) {
        self.interval = max(0.001, interval)
    }

    public mutating func ingest(
        deltaX: CGFloat,
        deltaY: CGFloat,
        now: CFTimeInterval,
        isGestureStart: Bool,
        isGestureEnd: Bool
    ) -> Action {
        if isGestureEnd {
            let totalX = pendingDeltaX + deltaX
            let totalY = pendingDeltaY + deltaY
            let hadPending = hasPending
            pendingDeltaX = 0
            pendingDeltaY = 0
            hasPending = false
            if hadPending {
                lastFlushTime = now
                return .flushImmediate(deltaX: totalX, deltaY: totalY)
            }
            return .passThrough
        }

        guard deltaX != 0 || deltaY != 0 else {
            return .passThrough
        }

        let elapsed = now - lastFlushTime
        if !hasPending && (isGestureStart || elapsed >= interval) {
            lastFlushTime = now
            return .passThrough
        }

        pendingDeltaX += deltaX
        pendingDeltaY += deltaY
        hasPending = true

        if elapsed >= interval {
            let totalX = pendingDeltaX
            let totalY = pendingDeltaY
            pendingDeltaX = 0
            pendingDeltaY = 0
            hasPending = false
            lastFlushTime = now
            return .flushImmediate(deltaX: totalX, deltaY: totalY)
        }

        return .buffered(flushDelay: max(0.001, interval - elapsed))
    }

    public mutating func drainPending(now: CFTimeInterval) -> (deltaX: CGFloat, deltaY: CGFloat)? {
        guard hasPending else { return nil }
        let dx = pendingDeltaX
        let dy = pendingDeltaY
        pendingDeltaX = 0
        pendingDeltaY = 0
        hasPending = false
        lastFlushTime = now
        return (dx, dy)
    }

    public mutating func reset() {
        pendingDeltaX = 0
        pendingDeltaY = 0
        hasPending = false
        lastFlushTime = -.infinity
    }
}
#endif
