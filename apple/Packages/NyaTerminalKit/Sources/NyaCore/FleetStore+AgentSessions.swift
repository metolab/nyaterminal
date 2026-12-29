import Foundation

extension FleetStore {
    // MARK: - Native Agent Session Selection & Catalog

    public func orderedAgentSessions(for node: CoreNodeInfo) -> [CoreAgentSessionInfo] {
        node.agentSessions.sorted { lhs, rhs in
            let lPin = lhs.labels[LabelKey.pinned] == "true"
            let rPin = rhs.labels[LabelKey.pinned] == "true"
            if lPin != rPin { return lPin }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
            return lhs.sessionId < rhs.sessionId
        }
    }

    public func selectedAgentSession() -> CoreAgentSessionInfo? {
        guard let sel = agentSelection else { return nil }
        return nodes
            .first(where: { $0.nodeId == sel.nodeId })?
            .agentSessions
            .first(where: { $0.sessionId == sel.sessionId })
    }

    public func selectAgentSession(_ target: AgentSessionSelection) {
        if selection != nil {
            selection = nil
        }
        if agentSelection != target {
            agentSelection = target
        }
        userSelectionRevision &+= 1
        acknowledgeAgentSession(nodeId: target.nodeId, sessionId: target.sessionId)
    }

    // MARK: - Native Agent RPCs

    @discardableResult
    public func refreshAgentProviders(on nodeId: String) async throws -> [CoreProviderAvailability] {
        guard let client else {
            throw NSError(domain: "NyaCore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Core unavailable"])
        }
        let list = try await client.listAgentProviders(nodeId: nodeId)
        agentProvidersByNode[nodeId] = list
        return list
    }

    public func createAgentSession(
        on nodeId: String,
        provider: AgentProviderKind,
        cwd: String? = nil,
        model: String? = nil,
        mode: String? = nil,
        effort: String? = nil,
        resumeExternalId: String? = nil,
        labels: [String: String] = [:]
    ) async throws -> CoreAgentSessionInfo {
        guard let client else {
            throw NSError(domain: "NyaCore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Core unavailable"])
        }
        let info = try await client.createAgentSession(
            nodeId: nodeId,
            provider: provider.rawValue,
            cwd: cwd,
            model: model,
            mode: mode,
            effort: effort,
            resumeExternalId: resumeExternalId,
            labels: labels
        )
        await refreshSnapshotNow()
        selectAgentSession(AgentSessionSelection(nodeId: nodeId, sessionId: info.sessionId))
        return info
    }

    public func closeAgentSession(nodeId: String, sessionId: String) async throws {
        guard let client else { return }
        try await client.closeAgentSession(nodeId: nodeId, sessionId: sessionId)
        onAgentNotificationCleared?(nodeId, sessionId)
        await refreshSnapshotNow()
    }

    public func patchAgentSessionLabels(
        nodeId: String,
        sessionId: String,
        set: [String: String],
        remove: [String] = []
    ) async throws {
        guard let client else { return }
        _ = try await client.patchAgentSessionLabels(
            nodeId: nodeId,
            sessionId: sessionId,
            set: set,
            remove: remove
        )
        await refreshSnapshotNow()
    }

    public func acknowledgeAgentSession(nodeId: String, sessionId: String) {
        onAgentNotificationCleared?(nodeId, sessionId)
        guard let client else { return }
        Task {
            try? await client.acknowledgeAgentSession(nodeId: nodeId, sessionId: sessionId)
        }
    }

    public func attachAgentSession(
        nodeId: String,
        sessionId: String,
        resumeEpoch: UInt64? = nil,
        lastSeq: UInt64? = nil,
        callback: AgentSessionStreamCallback
    ) async throws -> UInt64 {
        guard let client else {
            throw NSError(domain: "NyaCore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Core unavailable"])
        }
        return try await client.attachAgentSession(
            nodeId: nodeId,
            sessionId: sessionId,
            resumeEpoch: resumeEpoch,
            lastSeq: lastSeq,
            callback: callback
        )
    }

    public func detachAgentSession(token: UInt64) async {
        guard let client else { return }
        await client.detachAgentSession(token: token)
    }

    public func sendAgentPrompt(
        nodeId: String,
        sessionId: String,
        text: String,
        attachments: [AgentAttachment] = [],
        steer: Bool = false
    ) async throws {
        guard let client else {
            throw NSError(domain: "NyaCore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Core unavailable"])
        }
        let attachmentsJson: String? = attachments.isEmpty ? nil : {
            let data = try? JSONEncoder().encode(attachments)
            return data.flatMap { String(data: $0, encoding: .utf8) }
        }()
        try await client.sendAgentPrompt(
            nodeId: nodeId,
            sessionId: sessionId,
            text: text,
            attachmentsJson: attachmentsJson,
            steer: steer
        )
    }

    public func respondAgentInteraction(
        nodeId: String,
        sessionId: String,
        reply: InteractionReplyModel
    ) async throws {
        guard let client else {
            throw NSError(domain: "NyaCore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Core unavailable"])
        }
        let data = try JSONEncoder().encode(reply)
        guard let json = String(data: data, encoding: .utf8) else {
            throw NSError(domain: "NyaCore", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed encoding reply JSON"])
        }
        try await client.respondAgentInteraction(
            nodeId: nodeId,
            sessionId: sessionId,
            replyJson: json
        )
    }

    public func setAgentConfig(
        nodeId: String,
        sessionId: String,
        optionId: String,
        value: String
    ) async throws {
        guard let client else {
            throw NSError(domain: "NyaCore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Core unavailable"])
        }
        try await client.setAgentConfig(
            nodeId: nodeId,
            sessionId: sessionId,
            optionId: optionId,
            value: value
        )
    }

    public func cancelAgentTurn(
        nodeId: String,
        sessionId: String,
        subagentNodeId: String? = nil
    ) async throws {
        guard let client else { return }
        try await client.cancelAgentTurn(
            nodeId: nodeId,
            sessionId: sessionId,
            subagentNodeId: subagentNodeId
        )
    }

    public func refreshAgentQuota(
        nodeId: String,
        sessionId: String? = nil,
        provider: AgentProviderKind
    ) async throws -> AgentQuotaStateModel {
        guard let client else {
            throw NSError(domain: "NyaCore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Core unavailable"])
        }
        let json = try await client.refreshAgentQuota(
            nodeId: nodeId,
            sessionId: sessionId,
            provider: provider.rawValue
        )
        guard let data = json.data(using: .utf8) else {
            throw NSError(domain: "NyaCore", code: 3, userInfo: [NSLocalizedDescriptionKey: "Invalid quota UTF-8"])
        }
        return try JSONDecoder().decode(AgentQuotaStateModel.self, from: data)
    }
}
