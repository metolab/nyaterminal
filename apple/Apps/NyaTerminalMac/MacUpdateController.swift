import Foundation
import NyaApp
import NyaCore
import Sparkle

private final class ThreadSafeFeedURL: @unchecked Sendable {
    private let lock = NSLock()
    private var url: String

    init(_ initial: String) {
        self.url = initial
    }

    func get() -> String {
        lock.lock()
        defer { lock.unlock() }
        return url
    }

    func set(_ next: String) {
        lock.lock()
        url = next
        lock.unlock()
    }
}

/// Non-blocking Sparkle 2 coordinator supporting GitHub + CNB China mirror with async Happy
/// Eyeballs feed selection and automatic single-retry alternate-mirror fallback.
@MainActor
final class MacUpdateController: NSObject, SPUUpdaterDelegate {
    private static let githubFeedURL =
        "https://raw.githubusercontent.com/metolab/nyaterminal/channels/v1/mac/appcast.xml"
    private static let cnbFeedURL =
        "https://cnb.cool/lynmoe/nyaterminal/-/git/raw/channels/v1/mac/appcast-cnb.xml"

    private let feedBox: ThreadSafeFeedURL

    private var updaterController: SPUStandardUpdaterController!
    private var canCheckObservation: NSKeyValueObservation?
    private weak var store: FleetStore?
    private var started: Bool = false
    private var retriedAlternateInCycle: Bool = false

    let bridge: AppUpdateBridge

    override init() {
        let preferCNB = Self.shouldDefaultToCNB()
        let initialURL = preferCNB ? Self.cnbFeedURL : Self.githubFeedURL
        let initialLabel = preferCNB ? "CNB (initial)" : "GitHub (initial)"
        self.feedBox = ThreadSafeFeedURL(initialURL)

        var checkAction: (() -> Void)?
        var autoCheckAction: ((Bool) -> Void)?
        self.bridge = AppUpdateBridge(
            canCheckForUpdates: false,
            automaticallyChecksForUpdates: true,
            activeFeedSummary: initialLabel,
            onCheckNow: { checkAction?() },
            onSetAutoCheck: { enabled in autoCheckAction?(enabled) }
        )

        super.init()

        // Never start Sparkle when launched as a raw executable outside an .app bundle (e.g. smoke tests).
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            return
        }

        // Start Sparkle manually after async mirror selection so `feedURLString(for:)` is strictly O(1).
        self.updaterController = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: self,
            userDriverDelegate: nil
        )
        self.bridge.automaticallyChecksForUpdates = updaterController.updater.automaticallyChecksForUpdates

        checkAction = { [weak self] in
            self?.checkForUpdates()
        }
        autoCheckAction = { [weak self] enabled in
            self?.updaterController?.updater.automaticallyChecksForUpdates = enabled
        }

        self.canCheckObservation = updaterController.updater.observe(
            \.canCheckForUpdates,
            options: [.initial, .new]
        ) { [weak self] updater, _ in
            let canCheck = updater.canCheckForUpdates
            Task { @MainActor [weak self] in
                self?.bridge.canCheckForUpdates = canCheck
            }
        }
    }

    func attach(store: FleetStore) {
        self.store = store
        store.onUpdateSourceChanged = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.refreshFeedAndStartIfNeeded(triggerRetryReset: true)
            }
        }
        Task { @MainActor [weak self] in
            await self?.refreshFeedAndStartIfNeeded(triggerRetryReset: true)
        }
    }

    func checkForUpdates() {
        guard updaterController != nil else { return }
        retriedAlternateInCycle = false
        if !started {
            startUpdaterNow()
        }
        updaterController.checkForUpdates(nil)
    }

    // MARK: - SPUUpdaterDelegate (Main Thread Synchronous — STRICTLY O(1) Memory Read)

    nonisolated func feedURLString(for updater: SPUUpdater) -> String? {
        feedBox.get()
    }

    nonisolated func updater(
        _ updater: SPUUpdater,
        didFinishUpdateCycleFor updateCheck: SPUUpdateCheck,
        error: (any Error)?
    ) {
        guard let nsErr = error as NSError?, nsErr.domain == NSURLErrorDomain else {
            return
        }
        Task { @MainActor [weak self] in
            guard let self,
                  self.store?.updateSourceMode == .auto,
                  !self.retriedAlternateInCycle else {
                return
            }
            self.retriedAlternateInCycle = true
            let current = self.currentFeedURL()
            if current == Self.cnbFeedURL {
                self.setResolvedFeed(url: Self.githubFeedURL, label: "GitHub (fallback)")
            } else {
                self.setResolvedFeed(url: Self.cnbFeedURL, label: "CNB (fallback)")
            }
            if updateCheck == .updates {
                self.updaterController.updater.checkForUpdates()
            } else if updateCheck == .updatesInBackground {
                self.updaterController.updater.checkForUpdatesInBackground()
            }
        }
    }

    // MARK: - Non-blocking Async Source Selection

    private func refreshFeedAndStartIfNeeded(triggerRetryReset: Bool) async {
        guard updaterController != nil else { return }
        if triggerRetryReset {
            retriedAlternateInCycle = false
        }

        let mode = store?.updateSourceMode ?? .auto
        switch mode {
        case .github:
            setResolvedFeed(url: Self.githubFeedURL, label: "GitHub")
        case .cnb:
            setResolvedFeed(url: Self.cnbFeedURL, label: "CNB")
        case .custom:
            let base = (store?.customUpdateMirrorURL ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if !base.isEmpty {
                setResolvedFeed(url: "\(base)/channels/v1/mac/appcast.xml", label: "Custom Mirror")
            } else {
                setResolvedFeed(url: Self.githubFeedURL, label: "GitHub")
            }
        case .auto:
            let (url, label) = await Self.probeFastestAppcast(timeoutSeconds: 2.0)
            setResolvedFeed(url: url, label: label)
        }

        if !started {
            startUpdaterNow()
        }
    }

    private func startUpdaterNow() {
        guard !started, let updaterController else { return }
        started = true
        updaterController.startUpdater()
    }

    private func currentFeedURL() -> String {
        feedBox.get()
    }

    private func setResolvedFeed(url: String, label: String) {
        feedBox.set(url)
        bridge.activeFeedSummary = label
    }

    private static func shouldDefaultToCNB() -> Bool {
        let tz = TimeZone.current.identifier
        if tz.hasPrefix("Asia/Shanghai") || tz.hasPrefix("Asia/Chongqing")
            || tz.hasPrefix("Asia/Harbin") || tz.hasPrefix("Asia/Urumqi") {
            return true
        }
        return Locale.current.region?.identifier == "CN"
    }

    /// Happy Eyeballs async race (capped at `timeoutSeconds`) returning the fastest reachable appcast.
    private static func probeFastestAppcast(timeoutSeconds: Double) async -> (String, String) {
        let candidates: [(String, String)] = [
            (cnbFeedURL, "CNB (Auto)"),
            (githubFeedURL, "GitHub (Auto)"),
        ]
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = timeoutSeconds
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let winner: (String, String)? = await withTaskGroup(of: (String, String)?.self) { group in
            for (urlStr, label) in candidates {
                group.addTask {
                    guard let url = URL(string: urlStr) else { return nil }
                    var req = URLRequest(url: url)
                    req.httpMethod = "HEAD"
                    req.cachePolicy = .reloadIgnoringLocalCacheData
                    do {
                        let (_, resp) = try await session.data(for: req)
                        if let http = resp as? HTTPURLResponse, (200..<400).contains(http.statusCode) {
                            return (urlStr, label)
                        }
                    } catch {
                        return nil
                    }
                    return nil
                }
            }
            for await result in group {
                if let hit = result {
                    group.cancelAll()
                    return hit
                }
            }
            return nil
        }

        if let winner {
            return winner
        }
        return shouldDefaultToCNB()
            ? (cnbFeedURL, "CNB (Auto)")
            : (githubFeedURL, "GitHub (Auto)")
    }
}
