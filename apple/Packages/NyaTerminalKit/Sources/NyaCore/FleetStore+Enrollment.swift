import Foundation

extension FleetStore {
    // MARK: - Relay & Passkey Enrollment

    public func connectRelay() {
        let trimmed = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let client else { return }
        relayError = nil
        let insecure = allowInsecureTLS
        let pinned = effectivePinnedCertSHA256
        let customCA = effectiveCustomCAPem
        Task {
            await client.connectRelayWithTls(
                relayUrl: trimmed,
                insecure: insecure,
                pinnedCertSha256: pinned,
                customCaPem: customCA
            )
        }
    }

    public func reloadNode(_ nodeId: String) {
        guard let client else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            try? await client.reloadNode(nodeId: nodeId)
            await self.refreshSnapshotNow()
        }
    }

    public func startEnrollment(displayName: String) async throws -> CoreEnrollmentTicket {
        guard let client else {
            throw NSError(domain: "NyaCore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Core unavailable"])
        }
        let url = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let insecure = allowInsecureTLS
        let pinned = effectivePinnedCertSHA256
        let customCA = effectiveCustomCAPem
        let ticket = try await client.startEnrollmentWithTls(
            relayUrl: url,
            displayName: displayName,
            insecure: insecure,
            pinnedCertSha256: pinned,
            customCaPem: customCA
        )
        self.pendingEnrollment = ticket
        self.enrollmentStatus = "pending"
        beginPollingEnrollment(
            url: url,
            enrollmentId: ticket.enrollmentId,
            insecure: insecure,
            pinnedCertSHA256: pinned,
            customCAPem: customCA
        )
        return ticket
    }

    public func cancelPendingEnrollment() {
        pollTask?.cancel()
        pollTask = nil
        pendingEnrollment = nil
        enrollmentStatus = nil
    }

    private func beginPollingEnrollment(
        url: String,
        enrollmentId: String,
        insecure: Bool,
        pinnedCertSHA256: String?,
        customCAPem: String?
    ) {
        pollTask?.cancel()
        guard let client = self.client else { return }
        pollTask = Task { @MainActor [weak self] in
            let deadline = Date().addingTimeInterval(600)
            while !Task.isCancelled && Date() < deadline {
                do {
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                // Rebind weakly inside each iteration so `pollTask` never retains `FleetStore`
                // across `Task.sleep` or network RPC suspension points.
                guard let suspended = self?.isAppSuspended else { return }
                if suspended {
                    continue
                }
                do {
                    let status = try await client.pollEnrollmentWithTls(
                        relayUrl: url,
                        enrollmentId: enrollmentId,
                        insecure: insecure,
                        pinnedCertSha256: pinnedCertSHA256,
                        customCaPem: customCAPem
                    )
                    guard !Task.isCancelled, let store = self else { return }
                    store.enrollmentStatus = status
                    if status == "approved" {
                        store.pendingEnrollment = nil
                        store.connectRelay()
                        return
                    } else if status == "rejected" || status == "expired" {
                        store.pendingEnrollment = nil
                        return
                    }
                } catch {
                    if Task.isCancelled { return }
                    continue
                }
            }
            if !Task.isCancelled, let store = self, store.pendingEnrollment?.enrollmentId == enrollmentId {
                store.enrollmentStatus = "expired"
                store.pendingEnrollment = nil
            }
        }
    }
}
