import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// The system's way to go on running for a while after leaving the screen, on a device that has one.
protocol BackgroundTime: Sendable {
    /// Returns a token, or `nil` if the system said no. `onExpiry` runs if the time runs out.
    @MainActor func begin(onExpiry: @escaping @MainActor @Sendable () -> Void) -> Int?
    @MainActor func end(_ token: Int)
}

/// Asks for time while a transfer is running and the app is not on screen, and gives it back as soon as nothing is. iOS gives about half
/// a minute, and there is no background session here, so a bigger transfer is cut. It keeps its temporary file and goes on when the
/// app comes back, by the retries it already has. On a Mac there is nothing to ask for.
@MainActor
final class TransferBackgroundKeeper {
    private let time: any BackgroundTime
    private var token: Int?
    private var isInBackground = false
    private var hasActiveTransfers = false
    /// The time this stay in the background had is used up, or was refused. Asking again after it ran out is what the system
    /// tells apps not to do, and every transfer update would ask. Coming back to the screen starts a new stay.
    private var isSpent = false

    init(time: any BackgroundTime) {
        self.time = time
    }

    func sceneChanged(inBackground: Bool) {
        if !inBackground { isSpent = false }
        isInBackground = inBackground
        evaluate()
    }

    func transfersChanged(active: Bool) {
        hasActiveTransfers = active
        evaluate()
    }

    private func evaluate() {
        let wanted = isInBackground && hasActiveTransfers
        if wanted, token == nil, !isSpent {
            token = time.begin { [weak self] in self?.expired() }
            if token == nil { isSpent = true }
        } else if !wanted, let current = token {
            token = nil
            time.end(current)
        }
    }

    private func expired() {
        isSpent = true
        guard let current = token else { return }
        token = nil
        time.end(current)
    }
}

#if canImport(UIKit)
struct SystemBackgroundTime: BackgroundTime {
    @MainActor func begin(onExpiry: @escaping @MainActor @Sendable () -> Void) -> Int? {
        let task = UIApplication.shared.beginBackgroundTask(withName: "nyaterminal.transfer") {
            MainActor.assumeIsolated { onExpiry() }
        }
        return task == .invalid ? nil : task.rawValue
    }

    @MainActor func end(_ token: Int) {
        UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: token))
    }
}
#else
struct SystemBackgroundTime: BackgroundTime {
    @MainActor func begin(onExpiry: @escaping @MainActor @Sendable () -> Void) -> Int? { nil }
    @MainActor func end(_ token: Int) {}
}
#endif
