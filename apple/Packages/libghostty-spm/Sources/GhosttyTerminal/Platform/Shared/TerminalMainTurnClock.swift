//
//  TerminalMainTurnClock.swift
//  libghostty-spm
//

#if canImport(UIKit) || canImport(AppKit)
    import CoreFoundation
    import QuartzCore

    /// Records the main run-loop wake timestamp so per-frame scroll presentation waits
    /// (`0023-smooth-scroll-presented`) budget strictly from turn start rather than stacking
    /// on top of event delivery time.
    @MainActor
    enum TerminalMainTurnClock {
        private nonisolated(unsafe) static var wokeAt: CFTimeInterval = 0
        private static var installed = false

        static func install() {
            guard !installed else { return }
            installed = true
            wokeAt = CACurrentMediaTime()
            let observer = CFRunLoopObserverCreateWithHandler(
                nil,
                CFRunLoopActivity.afterWaiting.rawValue,
                true,
                0,
            ) { _, _ in
                wokeAt = CACurrentMediaTime()
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        }

        static var turnStart: CFTimeInterval { wokeAt }
    }
#endif
