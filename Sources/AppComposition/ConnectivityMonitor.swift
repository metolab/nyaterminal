import Foundation
import Network

/// Says when the network came back. Asking the system about paths raises no permission prompt.
final class ConnectivityMonitor: Sendable {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "moe.lyn.nyaterminal.connectivity")

    /// `onRecovery` runs each time a path is reported usable, including the first report at start, when
    /// retrying what is in backoff costs nothing.
    func start(onRecovery: @escaping @Sendable () async -> Void) {
        monitor.pathUpdateHandler = { path in
            guard path.status == .satisfied else { return }
            Task { await onRecovery() }
        }
        monitor.start(queue: queue)
    }

    deinit {
        monitor.cancel()
    }
}
