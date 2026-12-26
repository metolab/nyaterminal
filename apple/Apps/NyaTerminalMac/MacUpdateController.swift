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
    private var autoCheckObservation: NSKeyValueObservation?
    private weak var store: FleetStore?
    private var started: Bool = false
    private var retriedAlternateInCycle: Bool = false
    private var probeGeneration: UInt64 = 0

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
        self.autoCheckObservation = updaterController.updater.observe(
            \.automaticallyChecksForUpdates,
            options: [.new]
        ) { [weak self] updater, _ in
            let autoCheck = updater.automaticallyChecksForUpdates
            Task { @MainActor [weak self] in
                guard let self, self.bridge.automaticallyChecksForUpdates != autoCheck else { return }
                self.bridge.automaticallyChecksForUpdates = autoCheck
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
        let retryable = Self.shouldFallbackToAlternateMirror(for: error)
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard retryable, self.store?.updateSourceMode == .auto else {
                // Reset retry latch once a cycle succeeds or terminates with a non-retryable outcome
                // so future scheduled 24h background checks retain single-retry mirror fallback.
                self.retriedAlternateInCycle = false
                return
            }
            if self.retriedAlternateInCycle {
                // Alternate mirror also failed; end this cycle cleanly and re-arm for the next cycle.
                self.retriedAlternateInCycle = false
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

    /// Recursively unwraps `NSUnderlyingErrorKey` to decide whether a Sparkle 2 cycle error is a
    /// transport/mirror failure eligible for single-retry alternate-mirror fallback.
    /// Explicitly excludes non-network Sparkle outcomes (`noUpdateError`, `signatureError`,
    /// `validationError`, `installationCanceledError`).
    nonisolated static func shouldFallbackToAlternateMirror(for error: (any Error)?) -> Bool {
        guard let root = error as NSError? else { return false }

        // Sparkle 2 wraps URL/HTTP errors inside `SUSparkleErrorDomain`, while also reporting
        // non-network outcomes (already up-to-date, EdDSA signature failure, validation failure,
        // user cancellation) in the same domain. Never fall back on those terminal outcomes.
        let nonRetryableSparkleCodes: Set<Int> = [
            Int(SUError.noUpdateError.rawValue),
            Int(SUError.signatureError.rawValue),
            Int(SUError.validationError.rawValue),
            Int(SUError.installationCanceledError.rawValue),
        ]
        let retryableSparkleCodes: Set<Int> = [
            Int(SUError.appcastError.rawValue),
            Int(SUError.appcastParseError.rawValue),
            Int(SUError.downloadError.rawValue),
        ]

        var visited: Set<ObjectIdentifier> = []
        var cursor: NSError? = root
        var sawRetryableSparkleCode = false

        while let current = cursor {
            if !visited.insert(ObjectIdentifier(current)).inserted {
                break
            }
            if current.domain == SUSparkleErrorDomain {
                if nonRetryableSparkleCodes.contains(current.code) {
                    return false
                }
                if retryableSparkleCodes.contains(current.code) {
                    sawRetryableSparkleCode = true
                }
            }
            if current.domain == NSURLErrorDomain {
                return current.code != NSURLErrorCancelled
            }
            cursor = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return sawRetryableSparkleCode
    }

    // MARK: - Non-blocking Async Source Selection

    private func refreshFeedAndStartIfNeeded(triggerRetryReset: Bool) async {
        guard updaterController != nil else { return }
        probeGeneration &+= 1
        let gen = probeGeneration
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
            let (url, label) = await Self.probeFastestAppcast(timeoutSeconds: 2.5)
            // Ignore stale probe results if the user switched update source while probing.
            guard gen == probeGeneration else { return }
            setResolvedFeed(url: url, label: label)
        }

        guard gen == probeGeneration else { return }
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

    /// Happy Eyeballs async race (capped at `timeoutSeconds`) returning the fastest reachable
    /// valid XML/RSS appcast (rejecting captive-portal HTML 200 responses).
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
                    req.httpMethod = "GET"
                    req.setValue("bytes=0-511", forHTTPHeaderField: "Range")
                    req.cachePolicy = .reloadIgnoringLocalCacheData
                    do {
                        let (data, resp) = try await session.data(for: req)
                        guard let http = resp as? HTTPURLResponse,
                              http.statusCode == 200 || http.statusCode == 206,
                              Self.looksLikeXMLAppcast(data)
                        else {
                            return nil
                        }
                        return (urlStr, label)
                    } catch {
                        return nil
                    }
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

    private nonisolated static func looksLikeXMLAppcast(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        let prefix = data.prefix(512)
        // Lossy UTF-8 decoding prevents rejecting valid appcasts when byte 512 bisects a multi-byte character.
        var text = String(decoding: prefix, as: UTF8.self)
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Require `<rss` (either directly or after `<?xml ...?>`) so XHTML captive portals are rejected.
        return trimmed.hasPrefix("<rss") || (trimmed.hasPrefix("<?xml") && trimmed.contains("<rss"))
    }
}
