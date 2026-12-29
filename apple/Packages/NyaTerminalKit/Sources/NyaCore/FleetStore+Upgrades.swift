import Foundation

extension FleetStore {
    // MARK: - Remote Host Daemon Upgrade (Signed Channel Manifest + Transparent E2EE Fallback)

    public nonisolated static func normalizeVersion(_ raw: String?) -> String {
        guard let raw else { return "" }
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["host-", "relay-", "mac-", "ios-", "cli-"] {
            if s.hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count))
                break
            }
        }
        // Strip ONLY leading `v`/`V` so prereleases ending in `v` (e.g. `0.4.0-dev`) stay intact.
        while s.first == "v" || s.first == "V" {
            s.removeFirst()
        }
        return s
    }

    /// SemVer 2.0.0 §11 comparison (dot-separated prerelease identifiers compare numerically when both are numeric).
    public nonisolated static func compareSemVer(_ a: String, _ b: String) -> ComparisonResult? {
        func isAsciiDigits(_ s: Substring) -> Bool {
            !s.isEmpty && s.unicodeScalars.allSatisfy { $0.value >= 0x30 && $0.value <= 0x39 }
        }
        func parse(_ raw: String) -> (UInt64, UInt64, UInt64, [String]?)? {
            let norm = normalizeVersion(raw)
            guard !norm.isEmpty else { return nil }
            let coreAndPre = norm.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)[0]
            let preParts = coreAndPre.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            let coreSegs = preParts[0].split(separator: ".", omittingEmptySubsequences: false)
            guard coreSegs.count == 3,
                  coreSegs.allSatisfy(isAsciiDigits),
                  let major = UInt64(coreSegs[0]),
                  let minor = UInt64(coreSegs[1]),
                  let patch = UInt64(coreSegs[2])
            else {
                return nil
            }
            if preParts.count > 1 {
                let preRaw = preParts[1]
                guard !preRaw.isEmpty else { return nil }
                let ids = preRaw.split(separator: ".", omittingEmptySubsequences: false)
                guard ids.allSatisfy({ !$0.isEmpty }) else { return nil }
                return (major, minor, patch, ids.map(String.init))
            }
            return (major, minor, patch, nil)
        }
        guard let va = parse(a), let vb = parse(b) else { return nil }
        if va.0 != vb.0 { return va.0 < vb.0 ? .orderedAscending : .orderedDescending }
        if va.1 != vb.1 { return va.1 < vb.1 ? .orderedAscending : .orderedDescending }
        if va.2 != vb.2 { return va.2 < vb.2 ? .orderedAscending : .orderedDescending }
        switch (va.3, vb.3) {
        case (nil, nil): return .orderedSame
        case (nil, .some): return .orderedDescending
        case (.some, nil): return .orderedAscending
        case let (.some(idsA), .some(idsB)):
            for (ia, ib) in zip(idsA, idsB) {
                if ia == ib { continue }
                let na = isAsciiDigits(ia[...]) ? UInt64(ia) : nil
                let nb = isAsciiDigits(ib[...]) ? UInt64(ib) : nil
                switch (na, nb) {
                case let (.some(x), .some(y)):
                    return x < y ? .orderedAscending : .orderedDescending
                case (.some, nil):
                    return .orderedAscending
                case (nil, .some):
                    return .orderedDescending
                case (nil, nil):
                    return ia < ib ? .orderedAscending : .orderedDescending
                }
            }
            if idsA.count != idsB.count {
                return idsA.count < idsB.count ? .orderedAscending : .orderedDescending
            }
            return .orderedSame
        }
    }

    public var latestHostVersion: String? {
        guard let ver = hostChannelManifest?.version else { return nil }
        let norm = Self.normalizeVersion(ver)
        return norm.isEmpty ? nil : norm
    }

    public var isHostUpdateProtocolCompatible: Bool {
        hostChannelManifest?.protocolCompatible ?? true
    }

    public func isNodeOutdated(_ node: CoreNodeInfo) -> Bool {
        guard node.isHost else { return false }
        guard let target = latestHostVersion else { return false }
        guard let cur = node.version, !Self.normalizeVersion(cur).isEmpty else { return false }
        return Self.compareSemVer(cur, target) == .orderedAscending
    }

    public func isNodeUpgrading(_ node: CoreNodeInfo) -> Bool {
        if nodeUpgradeBusy.contains(node.nodeId) { return true }
        guard let stage = node.upgrade?.stage else { return false }
        return !["idle", "failed", "cancelled"].contains(stage)
    }

    public func outdatedOnlineHostNodes() -> [CoreNodeInfo] {
        orderedNodes().filter { node in
            node.isHost && node.connected && isNodeOutdated(node)
        }
    }

    public func refreshRelayVersionInfo() {
        refreshHostChannelManifest()
        guard let client else { return }
        let url = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else { return }
        let insecure = allowInsecureTLS
        let pinned = effectivePinnedCertSHA256
        let customCA = effectiveCustomCAPem
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let info = try? await client.fetchRelayVersionWithTls(
                relayUrl: url,
                insecure: insecure,
                pinnedCertSha256: pinned,
                customCaPem: customCA
            ) {
                self.relayVersionInfo = info
            }
        }
    }

    public func refreshHostChannelManifest() {
        guard let client else { return }
        manifestTask?.cancel()
        manifestGeneration &+= 1
        let gen = manifestGeneration
        let channel = updateChannel.rawValue
        let source = effectiveUpdateSourceString
        let insecure = allowInsecureTLS
        manifestTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let m = try await client.fetchHostChannelManifest(
                    channel: channel,
                    source: source,
                    insecure: insecure
                )
                guard !Task.isCancelled, self.manifestGeneration == gen else { return }
                self.hostChannelManifest = m
                self.hostManifestError = nil
            } catch {
                guard !Task.isCancelled, self.manifestGeneration == gen else { return }
                self.hostManifestError = error.nyaDisplayMessage
            }
        }
    }

    public func upgradeRemoteNode(_ nodeId: String, force: Bool = false) async {
        await performRemoteNodeUpgrade(nodeId: nodeId, mode: .channelWithFallback(force: force))
    }

    public func upgradeRemoteNodePush(_ nodeId: String, force: Bool = false) async {
        await performRemoteNodeUpgrade(nodeId: nodeId, mode: .pushRelease(force: force))
    }

    public func upgradeRemoteNodePushFile(_ nodeId: String, fileURL: URL, force: Bool = true) async {
        await performRemoteNodeUpgrade(nodeId: nodeId, mode: .pushFile(url: fileURL, force: force))
    }

    public func cancelRemoteNodeUpgrade(_ nodeId: String) async {
        guard let client else { return }
        try? await client.cancelRemoteUpgrade(nodeId: nodeId)
        await refreshSnapshotNow()
    }

    public func clearNodeUpgradeMessage(_ nodeId: String) {
        nodeUpgradeMessages.removeValue(forKey: nodeId)
    }

    public func upgradeAllOutdatedHosts() async {
        guard !isUpgradingAllHosts else { return }
        guard isHostUpdateProtocolCompatible else { return }
        let targets = outdatedOnlineHostNodes().filter { !isNodeUpgrading($0) }
        guard !targets.isEmpty else { return }
        isUpgradingAllHosts = true
        defer { isUpgradingAllHosts = false }
        await withTaskGroup(of: Void.self) { group in
            for node in targets {
                let nodeId = node.nodeId
                group.addTask { @MainActor in
                    await self.upgradeRemoteNode(nodeId)
                }
            }
        }
    }

    private enum RemoteUpgradeMode {
        case channelWithFallback(force: Bool)
        case pushRelease(force: Bool)
        case pushFile(url: URL, force: Bool)
    }

    private func performRemoteNodeUpgrade(nodeId: String, mode: RemoteUpgradeMode) async {
        guard let client else { return }
        guard !nodeUpgradeBusy.contains(nodeId) else { return }

        if case .channelWithFallback = mode, let manifest = hostChannelManifest, !manifest.protocolCompatible {
            nodeUpgradeMessages[nodeId] = "Host v\(manifest.version) requires protocol v\(manifest.minProtocolVersion)+ — please update this app first."
            return
        }

        nodeUpgradeBusy.insert(nodeId)
        defer { nodeUpgradeBusy.remove(nodeId) }

        let channel = updateChannel.rawValue
        let source = effectiveUpdateSourceString
        let insecure = allowInsecureTLS

        let beforeInfo = try? await client.getHostInfo(nodeId: nodeId)
        let beforeGen = beforeInfo?.generation ?? 0
        let beforeVer = beforeInfo?.version ?? nodes.first(where: { $0.nodeId == nodeId })?.version ?? ""
        let beforeRollbackAt = beforeInfo?.lastRollback?.rolledBackAt

        var activeJobId: String
        var allowAutoPushFallback = false
        let forceFlag: Bool

        do {
            switch mode {
            case let .channelWithFallback(force):
                allowAutoPushFallback = true
                forceFlag = force
                nodeUpgradeMessages[nodeId] = "Checking signed host channel…"
                activeJobId = try await client.upgradeRemoteDaemon(
                    nodeId: nodeId,
                    channel: channel,
                    source: source,
                    force: force
                )
            case let .pushRelease(force):
                forceFlag = force
                nodeUpgradeMessages[nodeId] = "Downloading signed release & pushing via E2EE…"
                activeJobId = try await client.upgradeRemoteDaemonPush(
                    nodeId: nodeId,
                    channel: channel,
                    source: source,
                    insecure: insecure,
                    force: force
                )
            case let .pushFile(url, force):
                forceFlag = force
                let isArchive = url.path.lowercased().hasSuffix(".tar.gz")
                    || url.path.lowercased().hasSuffix(".tgz")
                nodeUpgradeMessages[nodeId] = "Pushing \(url.lastPathComponent) over E2EE…"
                activeJobId = try await client.upgradeRemoteDaemonPushFile(
                    nodeId: nodeId,
                    localPath: url.path,
                    isArchive: isArchive,
                    force: force
                )
            }
        } catch {
            nodeUpgradeMessages[nodeId] = "Failed: \(error.nyaDisplayMessage)"
            return
        }

        while true {
            let outcome = await waitForUpgradeJobOutcome(
                client: client,
                nodeId: nodeId,
                jobId: activeJobId,
                beforeGen: beforeGen,
                beforeVer: beforeVer,
                beforeRollbackAt: beforeRollbackAt
            )
            switch outcome {
            case .completed:
                return
            case .cancelled:
                nodeUpgradeMessages[nodeId] = "Cancelled"
                return
            case let .failed(errorCode, message):
                if allowAutoPushFallback && errorCode == "network_unreachable" {
                    allowAutoPushFallback = false
                    nodeUpgradeMessages[nodeId] = "Host cannot reach mirror — relaying verified update over E2EE…"
                    do {
                        activeJobId = try await client.upgradeRemoteDaemonPush(
                            nodeId: nodeId,
                            channel: channel,
                            source: source,
                            insecure: insecure,
                            force: forceFlag
                        )
                        continue
                    } catch {
                        nodeUpgradeMessages[nodeId] = "Failed (E2EE relay): \(error.nyaDisplayMessage)"
                        return
                    }
                }
                nodeUpgradeMessages[nodeId] = "Failed: \(message)"
                return
            case .timedOut:
                nodeUpgradeMessages[nodeId] = "Timed out waiting for daemon upgrade confirmation"
                return
            }
        }
    }

    private enum UpgradeJobOutcome {
        case completed
        case cancelled
        case failed(errorCode: String?, message: String)
        case timedOut
    }

    /// Event-driven wait for upgrade progress/completion, waking immediately on every incoming
    /// snapshot while probing `getHostInfo` post-handoff (including automatic rollback detection).
    private func waitForUpgradeJobOutcome(
        client: NyaTerminalClient,
        nodeId: String,
        jobId: String,
        beforeGen: UInt64,
        beforeVer: String,
        beforeRollbackAt: Int64?
    ) async -> UpgradeJobOutcome {
        let deadline = Date().addingTimeInterval(180)
        var sawHandoff = false
        var handoffAt: Date?
        var lastPostHandoffProbe: Date = .distantPast

        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observerId = UUID()
        snapshotObservers[observerId] = { continuation.yield(()) }
        defer {
            snapshotObservers.removeValue(forKey: observerId)
            continuation.finish()
        }

        // Periodic fallback tick (every 1.2s) drives post-handoff `getHostInfo` probes even if no snapshot arrives.
        let ticker = Task { @MainActor in
            while !Task.isCancelled && Date() < deadline {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                continuation.yield(())
            }
            continuation.finish()
        }
        defer { ticker.cancel() }

        // Evaluate immediately once before waiting.
        continuation.yield(())

        for await _ in stream {
            if Task.isCancelled { return .cancelled }
            if Date() >= deadline { break }

            if let curNode = nodes.first(where: { $0.nodeId == nodeId }) {
                if let upg = curNode.upgrade, upg.jobId == jobId {
                    switch upg.stage {
                    case "failed":
                        return .failed(errorCode: upg.errorCode, message: upg.error ?? "upgrade failed")
                    case "cancelled":
                        return .cancelled
                    case "handoff":
                        if !sawHandoff {
                            sawHandoff = true
                            handoffAt = Date()
                        }
                        nodeUpgradeMessages[nodeId] = "Switching daemon in-place (zero downtime)…"
                    case "downloading":
                        if let total = upg.totalBytes, total > 0 {
                            let pct = Int((Double(upg.downloadedBytes) / Double(total)) * 100.0)
                            nodeUpgradeMessages[nodeId] = "Downloading \(pct)%…"
                        } else {
                            nodeUpgradeMessages[nodeId] = upg.message ?? "Downloading…"
                        }
                    default:
                        if let msg = upg.message, !msg.isEmpty {
                            nodeUpgradeMessages[nodeId] = msg
                        }
                    }
                } else if sawHandoff && curNode.connected {
                    let newVer = Self.normalizeVersion(curNode.version)
                    let oldVer = Self.normalizeVersion(beforeVer)
                    if !newVer.isEmpty && !oldVer.isEmpty && newVer != oldVer {
                        nodeUpgradeMessages[nodeId] = "Upgraded v\(oldVer) → v\(newVer)"
                        if isAppSuspended {
                            deferReattach(nodeId: nodeId)
                        } else {
                            onNodeReconnected?(nodeId)
                        }
                        return .completed
                    }
                }
            }

            if sawHandoff,
               let startedHandoff = handoffAt,
               Date().timeIntervalSince(startedHandoff) >= 0.8,
               Date().timeIntervalSince(lastPostHandoffProbe) >= 1.0 {
                lastPostHandoffProbe = Date()
                if let after = try? await client.getHostInfo(nodeId: nodeId) {
                    if let rb = after.lastRollback, rb.rolledBackAt != beforeRollbackAt {
                        return .failed(errorCode: "rolled_back", message: "Rolled back: \(rb.reason)")
                    }
                    if after.generation > beforeGen
                        || Self.normalizeVersion(after.version) != Self.normalizeVersion(beforeVer) {
                        let fromText = beforeVer.isEmpty ? "" : "v\(Self.normalizeVersion(beforeVer)) → "
                        nodeUpgradeMessages[nodeId] = "Upgraded \(fromText)v\(after.version) (gen \(after.generation))"
                        await refreshSnapshotNow()
                        if isAppSuspended {
                            deferReattach(nodeId: nodeId)
                        } else {
                            onNodeReconnected?(nodeId)
                        }
                        return .completed
                    }
                }
            }
        }
        return .timedOut
    }
}
