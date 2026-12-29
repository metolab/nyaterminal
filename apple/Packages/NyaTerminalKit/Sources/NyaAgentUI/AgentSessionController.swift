import Foundation
import NyaCore
import Observation
import os

public struct AgentQueuedPrompt: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var text: String
    public var attachments: [AgentAttachment]
    public var stagedItems: [AgentComposerItem]
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        text: String,
        attachments: [AgentAttachment] = [],
        stagedItems: [AgentComposerItem] = [],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.text = text
        self.attachments = attachments
        self.stagedItems = stagedItems
        self.createdAt = createdAt
    }

    public var badgeSummary: String? {
        var files = 0
        var images = 0
        var pastes = 0
        if !stagedItems.isEmpty {
            for item in stagedItems {
                switch item.kind {
                case .file: files += 1
                case .image: images += 1
                case .pastedText: pastes += 1
                }
            }
        } else {
            for att in attachments {
                switch att.kind {
                case .file: files += 1
                case .image: images += 1
                }
            }
        }
        var parts: [String] = []
        if images > 0 { parts.append("\(images) img") }
        if files > 0 { parts.append("\(files) file") }
        if pastes > 0 { parts.append("\(pastes) paste") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    public var displayPreviewText: String {
        let lookup = Dictionary(uniqueKeysWithValues: stagedItems.map { ($0.id, $0) })
        let readable = AgentInlineDraftCodec.humanReadableText(from: text, tokens: lookup)
        if !readable.isEmpty { return readable }
        return badgeSummary ?? "[Attachment]"
    }
}

public enum AgentTurnLivePhase: Equatable, Sendable {
    case idle
    case sending
    case waitingResponse
    case thinking(preview: String?)
    case runningTool(verb: String, detail: String)
    case waitingApproval(tool: String)
    case responding
    case interrupting

    public var isActive: Bool {
        self != .idle
    }

    public var shortLabel: String {
        switch self {
        case .idle: return ""
        case .sending: return "Sending…"
        case .waitingResponse: return "Thinking…"
        case .thinking: return "Thinking…"
        case .runningTool(let verb, let detail):
            return detail.isEmpty ? "\(verb)…" : "\(verb) \(detail)"
        case .waitingApproval(let tool):
            return tool.isEmpty ? "Waiting for approval…" : "Waiting approval (\(tool))"
        case .responding: return "Responding…"
        case .interrupting: return "Interrupting turn…"
        }
    }
}

@MainActor
@Observable
public final class AgentSessionController {
    public let nodeId: String
    public let sessionId: String
    public var state: AgentSessionViewState {
        didSet { syncDerivedState() }
    }
    public var selectedNodeId: String {
        didSet {
            if selectedNodeId != oldValue {
                syncDerivedState()
            }
        }
    }
    public var draftText: String
    public var isAttaching: Bool
    public var isSending: Bool {
        didSet {
            if isSending != oldValue { syncLiveTurnPhase() }
        }
    }
    public var isSteerMode: Bool
    public var isRefreshingQuota: Bool
    public var actionError: String?

    // Isolated @Observable projections synced only on actual value changes (`!=`),
    // so high-frequency streaming text deltas in `state.items` NEVER re-render
    // `AgentComposerView`, `AgentMacTextEditor`, AppKit `Menu`s, `AgentBottomDockView`,
    // `AgentInteractionTray`, or `NyaAgentSurface`!
    public private(set) var cachedAgentStatus: String = "idle"
    public private(set) var cachedProvider: AgentProviderKind? = nil
    public private(set) var cachedCwd: String? = nil
    public private(set) var cachedCapabilities: AgentCapabilitiesModel = AgentCapabilitiesModel()
    public private(set) var cachedConfigOptions: [AgentConfigOption] = []
    public private(set) var cachedCommands: [AgentSlashCommand] = []
    public private(set) var cachedUsage: AgentUsageStateModel = AgentUsageStateModel()
    public private(set) var cachedQuota: AgentQuotaStateModel? = nil
    public private(set) var cachedPromptSuggestions: [String] = []
    public private(set) var cachedPendingInteractions: [PendingInteractionModel] = []
    public private(set) var cachedSubagents: [SubagentInfoModel] = []
    public private(set) var cachedLatestPlan: AgentTimelineItem.PlanPayload? = nil
    public private(set) var cachedRootToolCount: Int = 0
    public private(set) var cachedClosedReason: String? = nil
    public private(set) var cachedLastError: String? = nil
    public private(set) var cachedLiveTurnPhase: AgentTurnLivePhase = .idle

    // Commercial-grade turn feedback, interrupt, queue, inline tokens, focus & history state.
    /// Registry of all inline composer tokens (`.file`, `.image`, `.pastedText`) referenced by
    /// `\u{E000}<UUID>\u{E001}` sentinels inside `draftText` (preserving exact caret order & Undo!).
    public var inlineTokens: [UUID: AgentComposerItem] = [:]
    public var inlineTokensRevision: Int = 0
    /// Metadata recorded for sent user prompts so `AgentUserStripView` renders interactive inline
    /// image/file/pasted-text pills with direct hover image preview & click-to-open even after send!
    public var sentPromptRecords: [AgentSentPromptRecord] = []
    public var queuedPrompts: [AgentQueuedPrompt] = []
    public var isQueuePaused: Bool = false
    public var optimisticPromptId: String? = nil
    public var optimisticPromptText: String? = nil {
        didSet {
            if optimisticPromptText != oldValue { syncLiveTurnPhase() }
        }
    }
    public var turnStartedAt: Date? = nil
    public var isInterrupting: Bool = false {
        didSet {
            if isInterrupting != oldValue { syncLiveTurnPhase() }
        }
    }
    public var interruptRequestedAt: Date? = nil
    public var sentHistory: [String] = []
    public var focusRequestNonce: Int = 0
    @ObservationIgnored var macInlineTokenInserter: ((AgentComposerItem) -> Bool)? = nil
    @ObservationIgnored private var nextPastedTextIndex: Int = 1
    @ObservationIgnored private var nextPastedImageIndex: Int = 1

    @ObservationIgnored private var streamToken: UInt64?
    @ObservationIgnored private var attachTask: Task<Void, Never>?
    @ObservationIgnored private var attachGeneration: UInt64 = 0
    @ObservationIgnored private var deinitDetachHandler: (() -> Void)?
    @ObservationIgnored private weak var attachedStore: FleetStore?
    @ObservationIgnored private var isDrainInFlight: Bool = false
    @ObservationIgnored private var optimisticBaselineUserCount: Int = 0
    @ObservationIgnored private var optimisticBaselineSeq: UInt64 = 0
    @ObservationIgnored private var historyCursor: Int? = nil
    @ObservationIgnored private var stashedDraftBeforeHistory: String = ""

    public init(nodeId: String, sessionId: String, initialInfo: CoreAgentSessionInfo? = nil) {
        self.nodeId = nodeId
        self.sessionId = sessionId
        var seeded = AgentSessionViewState()
        if let initialInfo {
            if let wireInfo = Self.makeWireInfo(from: initialInfo) {
                seeded.info = wireInfo
            }
            seeded.usage.contextUsed = initialInfo.contextUsed
            seeded.usage.contextWindow = initialInfo.contextWindow
        }
        self.state = seeded
        self.selectedNodeId = "root"
        self.draftText = ""
        self.isAttaching = false
        self.isSending = false
        self.isSteerMode = false
        self.isRefreshingQuota = false
        self.actionError = nil
        syncDerivedState()
    }

    deinit {
        attachTask?.cancel()
        deinitDetachHandler?()
    }

    // MARK: - Derived State

    public var isAttached: Bool {
        streamToken != nil || attachTask != nil
    }

    public var isWorking: Bool {
        cachedAgentStatus == "working" || optimisticPromptText != nil
    }

    public var isWaiting: Bool {
        cachedAgentStatus == "waiting" || !cachedPendingInteractions.isEmpty
    }

    public var isBusy: Bool {
        isWorking || isWaiting || isSending
    }

    public var canInterruptCurrentNode: Bool {
        if selectedNodeId == "root" {
            return isWorking || isWaiting
        }
        guard let sub = selectedSubagent else { return false }
        return sub.status == .running || sub.status == .waiting
    }

    /// Allows retrying interrupt if the backend has not unwound after 3 seconds.
    public var canRetryInterrupt: Bool {
        guard isInterrupting else { return true }
        guard let since = interruptRequestedAt else { return true }
        return Date().timeIntervalSince(since) >= 3.0
    }

    public var capabilities: AgentCapabilitiesModel {
        cachedCapabilities
    }

    public var canSteer: Bool {
        capabilities.supportsSteer && cachedAgentStatus == "working"
    }

    public var selectedSubagent: SubagentInfoModel? {
        guard selectedNodeId != "root" else { return nil }
        return cachedSubagents.first(where: { $0.nodeId == selectedNodeId })
    }

    public var activeSubagentCount: Int {
        cachedSubagents.filter { $0.status == .running || $0.status == .waiting }.count
    }

    /// Returns the latest plan for the active node (returning `nil` if the latest plan explicitly cleared entries).
    public var latestPlan: AgentTimelineItem.PlanPayload? {
        cachedLatestPlan
    }

    public var planCompletedCount: Int {
        guard let plan = cachedLatestPlan else { return 0 }
        return plan.entries.filter { entry in
            let s = entry.status.lowercased()
            return s == "completed" || s == "done"
        }.count
    }

    public var rootToolCount: Int {
        cachedRootToolCount
    }

    public var activeTurnStartDate: Date? {
        if selectedNodeId == "root" {
            return turnStartedAt
        }
        if let started = selectedSubagent?.startedAt, started > 0 {
            return Date(timeIntervalSince1970: TimeInterval(started))
        }
        return nil
    }

    public var subagentAncestry: [SubagentInfoModel] {
        guard selectedNodeId != "root" else { return [] }
        var chain: [SubagentInfoModel] = []
        var visited: Set<String> = ["root"]
        var currentId = selectedNodeId
        while currentId != "root", !visited.contains(currentId) {
            visited.insert(currentId)
            guard let sub = cachedSubagents.first(where: { $0.nodeId == currentId }) else {
                break
            }
            chain.append(sub)
            currentId = sub.parentNodeId
        }
        return chain.reversed()
    }

    /// Cached real-time turn progress phase (only mutates when phase actually changes, avoiding
    /// composer/statusline invalidation on every streaming character delta).
    public var liveTurnPhase: AgentTurnLivePhase {
        cachedLiveTurnPhase
    }

    private func syncDerivedState() {
        let nextStatus = state.info?.agent.status ?? "idle"
        if cachedAgentStatus != nextStatus { cachedAgentStatus = nextStatus }
        let nextProvider = state.info?.provider
        if cachedProvider != nextProvider { cachedProvider = nextProvider }
        let nextCwd = state.info?.cwd
        if cachedCwd != nextCwd { cachedCwd = nextCwd }
        let nextCaps = state.info?.capabilities ?? AgentCapabilitiesModel()
        if cachedCapabilities != nextCaps { cachedCapabilities = nextCaps }
        if cachedConfigOptions != state.configOptions { cachedConfigOptions = state.configOptions }
        if cachedCommands != state.commands { cachedCommands = state.commands }
        if cachedUsage != state.usage { cachedUsage = state.usage }
        if cachedQuota != state.quota { cachedQuota = state.quota }
        if cachedPromptSuggestions != state.promptSuggestions { cachedPromptSuggestions = state.promptSuggestions }
        if cachedPendingInteractions != state.pendingInteractions { cachedPendingInteractions = state.pendingInteractions }
        if cachedSubagents != state.subagents { cachedSubagents = state.subagents }
        if cachedClosedReason != state.closedReason { cachedClosedReason = state.closedReason }
        if cachedLastError != state.lastError { cachedLastError = state.lastError }

        var nextPlan: AgentTimelineItem.PlanPayload? = nil
        var foundNodePlan = false
        var rootTools = 0
        for item in state.items {
            if case .toolCall(let t) = item, t.nodeId == "root" {
                rootTools += 1
            }
        }
        for item in state.items.reversed() {
            if case .plan(let payload) = item, payload.nodeId == selectedNodeId {
                nextPlan = payload.entries.isEmpty ? nil : payload
                foundNodePlan = true
                break
            }
        }
        if !foundNodePlan && selectedNodeId != "root" {
            for item in state.items.reversed() {
                if case .plan(let payload) = item, payload.nodeId == "root" {
                    nextPlan = payload.entries.isEmpty ? nil : payload
                    break
                }
            }
        }
        if cachedLatestPlan != nextPlan { cachedLatestPlan = nextPlan }
        if cachedRootToolCount != rootTools { cachedRootToolCount = rootTools }

        syncLiveTurnPhase()
    }

    private func syncLiveTurnPhase() {
        let next = computeLiveTurnPhase()
        if cachedLiveTurnPhase != next {
            cachedLiveTurnPhase = next
        }
    }

    /// Computes the real-time turn progress phase for the currently viewed node.
    private func computeLiveTurnPhase() -> AgentTurnLivePhase {
        if selectedNodeId == "root" && isInterrupting {
            return .interrupting
        }
        if let pending = state.pendingInteractions.first(where: { $0.nodeId == selectedNodeId })
            ?? (selectedNodeId == "root" ? state.pendingInteractions.first : nil) {
            return .waitingApproval(tool: pending.toolName ?? pending.title)
        }
        if selectedNodeId == "root" && isSending {
            return .sending
        }

        let nodeIsActive: Bool = {
            if selectedNodeId == "root" {
                return isWorking
            }
            return selectedSubagent?.status == .running || selectedSubagent?.status == .waiting
        }()

        guard nodeIsActive else { return .idle }

        if selectedNodeId == "root" && optimisticPromptText != nil {
            return .thinking(preview: nil)
        }

        let items = state.items(forNode: selectedNodeId)
        var tailStart = items.count
        for idx in stride(from: items.count - 1, through: 0, by: -1) {
            if case .message(let m) = items[idx], m.role == .user {
                tailStart = idx + 1
                break
            }
            tailStart = idx
        }

        if tailStart < items.count {
            let tail = items[tailStart...]
            // Prioritize waitingApproval > running > pending tool call.
            let activeTool: AgentTimelineItem.ToolCallPayload? = {
                var running: AgentTimelineItem.ToolCallPayload?
                var pending: AgentTimelineItem.ToolCallPayload?
                for item in tail.reversed() {
                    if case .toolCall(let t) = item {
                        if t.status == .waitingApproval { return t }
                        if t.status == .running && running == nil { running = t }
                        if t.status == .pending && pending == nil { pending = t }
                    }
                }
                return running ?? pending
            }()

            if let tool = activeTool {
                if tool.status == .waitingApproval {
                    return .waitingApproval(tool: AgentFormatters.compactToolVerb(for: tool))
                }
                let verb = AgentFormatters.compactToolVerb(for: tool)
                let detail: String = {
                    if let path = AgentFormatters.extractFilePath(from: tool) {
                        return AgentFormatters.shortFileName(path)
                    }
                    if let cmd = AgentFormatters.extractPrimaryCommand(from: tool) {
                        let oneLine = cmd.replacingOccurrences(of: "\n", with: " ")
                        return oneLine.count > 40 ? String(oneLine.prefix(40)) + "…" : oneLine
                    }
                    return tool.title.count > 40 ? String(tool.title.prefix(40)) + "…" : tool.title
                }()
                return .runningTool(verb: verb, detail: detail)
            }

            if let last = tail.last {
                switch last {
                case .message(let m) where m.kind == .thinking:
                    return .thinking(preview: AgentTimelineGrouper.extractLastMeaningfulLine(from: m.text))
                case .message(let m) where m.role == .assistant && m.streaming:
                    return .responding
                default:
                    break
                }
            }
        }

        return .thinking(preview: nil)
    }

    // MARK: - Prompt History & Focus

    public func requestComposerFocus() {
        focusRequestNonce &+= 1
    }

    public func noteUserEditedDraft() {
        historyCursor = nil
    }

    public func stepPromptHistory(delta: Int) -> Bool {
        guard !sentHistory.isEmpty else { return false }
        if delta < 0 {
            if let cur = historyCursor {
                let next = max(0, cur - 1)
                historyCursor = next
                draftText = sentHistory[next]
                return true
            } else if draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                stashedDraftBeforeHistory = draftText
                historyCursor = sentHistory.count - 1
                draftText = sentHistory[sentHistory.count - 1]
                return true
            }
            return false
        } else {
            guard let cur = historyCursor else { return false }
            if cur + 1 < sentHistory.count {
                historyCursor = cur + 1
                draftText = sentHistory[cur + 1]
            } else {
                historyCursor = nil
                draftText = stashedDraftBeforeHistory
            }
            return true
        }
    }

    // MARK: - Stream Lifecycle

    public func attach(store: FleetStore) {
        attachedStore = store
        guard streamToken == nil, attachTask == nil else { return }
        startAttach(store: store, useResumeCursor: state.epoch > 0 && state.lastSeq > 0)
    }

    public func reattach(store: FleetStore) {
        attachedStore = store
        detachInternal(store: store)
        startAttach(store: store, useResumeCursor: true)
    }

    public func detach(store: FleetStore) {
        detachInternal(store: store)
    }

    private func detachInternal(store: FleetStore) {
        attachGeneration &+= 1
        attachTask?.cancel()
        attachTask = nil
        isAttaching = false
        deinitDetachHandler = nil
        if let token = streamToken {
            streamToken = nil
            Task {
                await store.detachAgentSession(token: token)
            }
        }
    }

    private func startAttach(store: FleetStore, useResumeCursor: Bool) {
        attachGeneration &+= 1
        let generation = attachGeneration
        isAttaching = true
        actionError = nil
        state.closedReason = nil

        let resumeEpoch: UInt64? = (useResumeCursor && state.epoch > 0) ? state.epoch : nil
        let lastSeq: UInt64? = (useResumeCursor && state.lastSeq > 0) ? state.lastSeq : nil
        let callbackBox = StreamCallbackBox(controller: self, generation: generation)
        let targetNodeId = nodeId
        let targetSessionId = sessionId

        attachTask = Task { @MainActor [weak self, weak store] in
            guard let self, let store else { return }
            defer {
                if self.attachGeneration == generation {
                    self.attachTask = nil
                    self.isAttaching = false
                }
            }
            do {
                let token = try await store.attachAgentSession(
                    nodeId: targetNodeId,
                    sessionId: targetSessionId,
                    resumeEpoch: resumeEpoch,
                    lastSeq: lastSeq,
                    callback: callbackBox
                )
                guard !Task.isCancelled, self.attachGeneration == generation else {
                    await store.detachAgentSession(token: token)
                    return
                }
                self.streamToken = token
                self.deinitDetachHandler = { [weak store] in
                    guard let store else { return }
                    Task { @MainActor in
                        await store.detachAgentSession(token: token)
                    }
                }
            } catch {
                guard !Task.isCancelled, self.attachGeneration == generation else { return }
                self.actionError = error.nyaDisplayMessage
            }
        }
    }

    /// Ordered inline tokens currently present inside `draftText`.
    public var stagedItems: [AgentComposerItem] {
        AgentInlineDraftCodec.orderedTokens(in: draftText, lookup: inlineTokens)
    }

    public var hasUploadingStagedItems: Bool {
        stagedItems.contains(where: \.isUploading)
    }

    public var hasFailedStagedItems: Bool {
        stagedItems.contains(where: { $0.uploadError != nil })
    }

    public var hasReadyStagedItems: Bool {
        stagedItems.contains(where: { !$0.isUploading && $0.uploadError == nil })
    }

    @MainActor
    private final class StagingCleanupCounter {
        private var remaining: Int
        private let directories: [URL]

        init(count: Int, directories: [URL]) {
            self.remaining = count
            self.directories = directories
        }

        func releaseOne() {
            remaining -= 1
            if remaining <= 0 {
                for dir in directories {
                    try? FileManager.default.removeItem(at: dir)
                }
            }
        }
    }

    // MARK: - Inline Composer Tokens (File / Image / Pasted Text Directly Inside Input Flow)

    /// Registers an inline token and inserts it directly at the active caret (or appends to `draftText`).
    @discardableResult
    public func insertInlineToken(_ item: AgentComposerItem) -> AgentComposerItem {
        inlineTokens[item.id] = item
        inlineTokensRevision &+= 1
        if let inserter = macInlineTokenInserter, inserter(item) {
            return item
        }
        #if os(macOS)
        let marker = AgentInlineDraftCodec.sentinel(for: item.id)
        #else
        let marker = item.promptInlineMarker
        #endif
        if !draftText.isEmpty && !draftText.hasSuffix(" ") && !draftText.hasSuffix("\n") {
            draftText.append(" ")
        }
        draftText.append(marker)
        draftText.append(" ")
        return item
    }

    /// Replaces a range (e.g. `@query` during `@file` completion) with an inline token in-place.
    @discardableResult
    public func replaceRangeWithInlineToken(_ range: Range<String.Index>, item: AgentComposerItem) -> AgentComposerItem {
        inlineTokens[item.id] = item
        inlineTokensRevision &+= 1
        #if os(macOS)
        let marker = AgentInlineDraftCodec.sentinel(for: item.id)
        #else
        let marker = item.promptInlineMarker
        #endif
        draftText.replaceSubrange(range, with: marker + " ")
        return item
    }

    @discardableResult
    public func addPastedText(_ raw: String) -> AgentComposerItem {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let idx = nextPastedTextIndex
        nextPastedTextIndex += 1
        let item = AgentComposerItem(kind: .pastedText(index: idx, content: normalized))
        return insertInlineToken(item)
    }

    public func inlinePastedText(id: UUID) {
        guard let item = inlineTokens[id],
              case .pastedText(_, let content) = item.kind else { return }
        draftText = AgentInlineDraftCodec.replacingToken(
            id,
            with: content,
            in: draftText,
            fallbackMarker: item.promptInlineMarker
        )
        inlineTokens.removeValue(forKey: id)
        inlineTokensRevision &+= 1
        historyCursor = nil
        requestComposerFocus()
    }

    public func removeStagedItem(id: UUID) {
        let fallback = inlineTokens[id]?.promptInlineMarker
        draftText = AgentInlineDraftCodec.removingToken(id, from: draftText, fallbackMarker: fallback)
        inlineTokens.removeValue(forKey: id)
        inlineTokensRevision &+= 1
    }

    @discardableResult
    public func removeLastStagedItem() -> Bool {
        guard let last = stagedItems.last else { return false }
        removeStagedItem(id: last.id)
        return true
    }

    /// Attaches one or more paths that already live on `self.nodeId` directly inline at the caret.
    public func attachHostPaths(
        _ paths: [String],
        store: FleetStore? = nil,
        replacingRange: Range<String.Index>? = nil
    ) {
        let isLocalHost = (store ?? attachedStore)?.nodes.first(where: { $0.nodeId == nodeId })?.activeCarrier == "local"
        var pendingRange = replacingRange
        for raw in paths {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if stagedItems.contains(where: { $0.hostPath == trimmed }) {
                if let range = pendingRange {
                    draftText.replaceSubrange(range, with: "")
                    pendingRange = nil
                }
                continue
            }
            let name = AgentFormatters.shortFileName(trimmed)
            let item: AgentComposerItem
            var thumbURLToLoad: URL? = nil
            if AgentComposerItem.isImageFileName(name) {
                let mime = AgentComposerItem.guessImageMime(for: name)
                let localPreview: String? = (isLocalHost && FileManager.default.fileExists(atPath: trimmed)) ? trimmed : nil
                let sizeBytes = localPreview.flatMap {
                    (try? FileManager.default.attributesOfItem(atPath: $0)[.size] as? NSNumber)?.int64Value
                }
                item = AgentComposerItem(
                    kind: .image(
                        path: trimmed,
                        displayName: name,
                        mimeType: mime,
                        localPreviewPath: localPreview,
                        thumbnailData: nil,
                        pixelWidth: nil,
                        pixelHeight: nil,
                        sizeBytes: sizeBytes
                    )
                )
                if let localPreview {
                    thumbURLToLoad = URL(fileURLWithPath: localPreview)
                }
            } else {
                var isDir: ObjCBool = false
                var sizeBytes: Int64?
                if isLocalHost && FileManager.default.fileExists(atPath: trimmed, isDirectory: &isDir) && !isDir.boolValue {
                    sizeBytes = (try? FileManager.default.attributesOfItem(atPath: trimmed)[.size] as? NSNumber)?.int64Value
                }
                item = AgentComposerItem(
                    kind: .file(
                        path: trimmed,
                        displayName: name,
                        sizeBytes: sizeBytes,
                        isDirectory: isDir.boolValue
                    )
                )
            }
            if let range = pendingRange {
                replaceRangeWithInlineToken(range, item: item)
                pendingRange = nil
            } else {
                insertInlineToken(item)
            }
            if let thumbURLToLoad {
                generateThumbnailAsync(itemId: item.id, fileURL: thumbURLToLoad)
            }
        }
    }

    private func generateThumbnailAsync(itemId: UUID, fileURL: URL) {
        Task { @MainActor [weak self] in
            let info = await Task.detached(priority: .utility) {
                AgentComposerItem.makeThumbnailInfo(fromFileURL: fileURL)
            }.value
            self?.patchImageThumbnail(itemId: itemId, info: info)
        }
    }

    private func generateThumbnailAsync(itemId: UUID, data: Data) {
        Task { @MainActor [weak self] in
            let info = await Task.detached(priority: .utility) {
                AgentComposerItem.makeThumbnailInfo(from: data)
            }.value
            self?.patchImageThumbnail(itemId: itemId, info: info)
        }
    }

    private func patchImageThumbnail(itemId: UUID, info: (thumbnailData: Data?, width: Int?, height: Int?)) {
        // Patch active inline token if present
        if var existing = inlineTokens[itemId],
           case .image(let path, let name, let mime, let localPrev, _, let prevW, let prevH, let sz) = existing.kind {
            existing.kind = .image(
                path: path,
                displayName: name,
                mimeType: mime,
                localPreviewPath: localPrev,
                thumbnailData: info.thumbnailData,
                pixelWidth: info.width ?? prevW,
                pixelHeight: info.height ?? prevH,
                sizeBytes: sz
            )
            inlineTokens[itemId] = existing
            inlineTokensRevision &+= 1
        }
        // Also patch queued prompts so fast enqueue before thumbnailing completes keeps crisp thumbs!
        for qIdx in queuedPrompts.indices {
            if let iIdx = queuedPrompts[qIdx].stagedItems.firstIndex(where: { $0.id == itemId }),
               case .image(let path, let name, let mime, let localPrev, _, let prevW, let prevH, let sz) = queuedPrompts[qIdx].stagedItems[iIdx].kind {
                queuedPrompts[qIdx].stagedItems[iIdx].kind = .image(
                    path: path,
                    displayName: name,
                    mimeType: mime,
                    localPreviewPath: localPrev,
                    thumbnailData: info.thumbnailData,
                    pixelWidth: info.width ?? prevW,
                    pixelHeight: info.height ?? prevH,
                    sizeBytes: sz
                )
            }
        }
        // Also patch already-sent records in case thumbnail finishes right after fast send!
        for rIdx in sentPromptRecords.indices {
            if let iIdx = sentPromptRecords[rIdx].items.firstIndex(where: { $0.id == itemId }),
               case .image(let path, let name, let mime, let localPrev, _, let prevW, let prevH, let sz) = sentPromptRecords[rIdx].items[iIdx].kind {
                var updated = sentPromptRecords[rIdx].items
                updated[iIdx].kind = .image(
                    path: path,
                    displayName: name,
                    mimeType: mime,
                    localPreviewPath: localPrev,
                    thumbnailData: info.thumbnailData,
                    pixelWidth: info.width ?? prevW,
                    pixelHeight: info.height ?? prevH,
                    sizeBytes: sz
                )
                sentPromptRecords[rIdx] = AgentSentPromptRecord(
                    id: sentPromptRecords[rIdx].id,
                    boundItemId: sentPromptRecords[rIdx].boundItemId,
                    sentPromptText: sentPromptRecords[rIdx].sentPromptText,
                    displayText: sentPromptRecords[rIdx].displayText,
                    items: updated
                )
            }
        }
    }

    private func recordSentPromptMetadata(_ record: AgentSentPromptRecord) {
        sentPromptRecords.append(record)
        if sentPromptRecords.count > 64 {
            sentPromptRecords.removeFirst(sentPromptRecords.count - 64)
        }
    }

    private func removeSentPromptMetadata(id: UUID) {
        sentPromptRecords.removeAll(where: { $0.id == id })
    }

    /// Finds rich interactive inline item metadata matching a specific timeline user message
    /// (preventing duplicate prompts with different files/images from overwriting earlier turns!).
    public func sentRecord(forUserMessageItemId itemId: String, text: String) -> AgentSentPromptRecord? {
        if let bound = sentPromptRecords.first(where: { $0.boundItemId == itemId }) {
            return bound
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if itemId.hasPrefix("opt:") {
            return sentPromptRecords.last(where: {
                $0.boundItemId == nil && ($0.sentPromptText == trimmed || $0.displayText == trimmed)
            })
        }
        // Chronological occurrence matching across root user messages with identical text.
        var occurrenceIdx = 0
        for item in state.items(forNode: selectedNodeId) {
            if case .message(let m) = item, m.role == .user {
                if m.itemId == itemId { break }
                if m.text.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed {
                    occurrenceIdx += 1
                }
            }
        }
        let matching = sentPromptRecords.filter {
            $0.sentPromptText == trimmed || $0.displayText == trimmed
        }
        guard !matching.isEmpty else { return nil }
        let safeIdx = min(occurrenceIdx, matching.count - 1)
        return matching[safeIdx]
    }

    /// Looks up a previously sent item by its inline marker (`[Image #1]` or `@file.swift`).
    public func lookupSentItem(matchingMarker marker: String) -> AgentComposerItem? {
        for rec in sentPromptRecords.reversed() {
            if let hit = rec.items.first(where: { $0.promptInlineMarker == marker }) {
                return hit
            }
        }
        return nil
    }

    /// Unified cross-platform ingestion for clipboard images, Finder/iOS files, and Files-drawer refs.
    /// - Local files on a local daemon keep their real path directly (zero duplicate copy!).
    /// - Clipboard screenshots & remote host files upload via `store.fileTransfer.ingestForTerminal`
    ///   while immediately displaying crisp uploading chips with off-MainActor generated thumbnails.
    public func ingestClipboardPayload(_ payload: ClipboardFilePayload, store: FleetStore) {
        attachedStore = store
        let isLocalHost = store.nodes.first(where: { $0.nodeId == nodeId })?.activeCarrier == "local"
        ingestPayloadParts(payload, store: store, isLocalHost: isLocalHost)
    }

    private func ingestPayloadParts(_ payload: ClipboardFilePayload, store: FleetStore, isLocalHost: Bool) {
        switch payload {
        case .mixed(let parts):
            for part in parts {
                ingestPayloadParts(part, store: store, isLocalHost: isLocalHost)
            }

        case .nyaFiles(let refs):
            var sameHostPaths: [String] = []
            var crossHostRefs: [FileTransferRef] = []
            for ref in refs {
                if ref.nodeId == nodeId {
                    sameHostPaths.append(ref.path)
                } else {
                    crossHostRefs.append(ref)
                }
            }
            if !sameHostPaths.isEmpty {
                attachHostPaths(sameHostPaths, store: store)
            }
            for ref in crossHostRefs {
                stageAndUploadSingle(
                    payload: .nyaFiles([ref]),
                    displayName: ref.name,
                    isImage: ref.category == .image,
                    isDirectory: ref.isDirectory,
                    sizeBytes: Int64(ref.size),
                    localPreviewPath: nil,
                    store: store
                )
            }

        case .localURLs(let urls, let cleanupDirs):
            guard !urls.isEmpty else {
                for dir in cleanupDirs { try? FileManager.default.removeItem(at: dir) }
                return
            }

            // Fast path: when targeting the local Mac daemon and URLs are real non-temporary user files,
            // reference their real path directly instead of duplicating them into /tmp!
            if isLocalHost && cleanupDirs.isEmpty {
                var directPaths: [String] = []
                for url in urls {
                    let accessed = url.startAccessingSecurityScopedResource()
                    let exists = FileManager.default.fileExists(atPath: url.path)
                    if exists {
                        directPaths.append(url.path)
                    }
                    if accessed { url.stopAccessingSecurityScopedResource() }
                }
                if !directPaths.isEmpty {
                    attachHostPaths(directPaths, store: store)
                    return
                }
            }

            // Ref-count staging cleanup directories so concurrent multi-file uploads never delete
            // a shared staging directory while sibling tasks are still reading from it.
            let cleanupCounter = cleanupDirs.isEmpty
                ? nil
                : StagingCleanupCounter(count: urls.count, directories: cleanupDirs)

            for url in urls {
                // Acquire security-scoped access synchronously before callback returns (required on iOS / sandboxed macOS).
                let accessed = url.startAccessingSecurityScopedResource()
                let name = url.lastPathComponent
                let isImage = AgentComposerItem.isImageFileName(name)
                var isDir: ObjCBool = false
                let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
                let size = exists && !isDir.boolValue
                    ? (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
                    : nil
                let itemId = stageAndUploadSingle(
                    payload: .localURLs([url], cleanupDirectories: []),
                    displayName: name,
                    isImage: isImage,
                    isDirectory: isDir.boolValue,
                    sizeBytes: size,
                    localPreviewPath: (isLocalHost && cleanupDirs.isEmpty) ? url.path : nil,
                    store: store,
                    securityScopedURL: accessed ? url : nil,
                    cleanupCounter: cleanupCounter,
                    generateThumbFromURL: (isImage && exists) ? url : nil
                )
                _ = itemId
            }

        case .dataItems(let items):
            for item in items {
                let displayName: String
                if item.isImage {
                    let idx = nextPastedImageIndex
                    nextPastedImageIndex += 1
                    displayName = "Image #\(idx)"
                } else {
                    displayName = item.fileName
                }
                let itemId = stageAndUploadSingle(
                    payload: .dataItems([item]),
                    displayName: displayName,
                    isImage: item.isImage,
                    isDirectory: false,
                    sizeBytes: Int64(item.data.count),
                    localPreviewPath: nil,
                    store: store
                )
                if item.isImage {
                    generateThumbnailAsync(itemId: itemId, data: item.data)
                }
            }
        }
    }

    @discardableResult
    private func stageAndUploadSingle(
        payload: ClipboardFilePayload,
        displayName: String,
        isImage: Bool,
        isDirectory: Bool,
        sizeBytes: Int64?,
        localPreviewPath: String?,
        store: FleetStore,
        securityScopedURL: URL? = nil,
        cleanupCounter: StagingCleanupCounter? = nil,
        generateThumbFromURL: URL? = nil
    ) -> UUID {
        let placeholder: AgentComposerItem
        if isImage {
            placeholder = AgentComposerItem(
                kind: .image(
                    path: "",
                    displayName: displayName,
                    mimeType: AgentComposerItem.guessImageMime(for: displayName),
                    localPreviewPath: localPreviewPath,
                    thumbnailData: nil,
                    pixelWidth: nil,
                    pixelHeight: nil,
                    sizeBytes: sizeBytes
                ),
                isUploading: true
            )
        } else {
            placeholder = AgentComposerItem(
                kind: .file(
                    path: "",
                    displayName: displayName,
                    sizeBytes: sizeBytes,
                    isDirectory: isDirectory
                ),
                isUploading: true
            )
        }
        let itemId = placeholder.id
        insertInlineToken(placeholder)

        let targetNode = nodeId
        let transferSvc = store.fileTransfer
        Task { @MainActor [weak self] in
            defer {
                if let scoped = securityScopedURL {
                    scoped.stopAccessingSecurityScopedResource()
                }
                cleanupCounter?.releaseOne()
            }
            // Generate thumbnail off MainActor while security scope & staging dir are guaranteed alive!
            if let thumbURL = generateThumbFromURL {
                let info = await Task.detached(priority: .utility) {
                    AgentComposerItem.makeThumbnailInfo(fromFileURL: thumbURL)
                }.value
                self?.patchImageThumbnail(itemId: itemId, info: info)
            }

            do {
                let uploadedPaths = try await transferSvc.ingestForTerminal(
                    payload: payload,
                    targetNodeId: targetNode
                )
                guard let self, var existing = self.inlineTokens[itemId] else { return }
                guard let finalPath = uploadedPaths.first, !finalPath.isEmpty else {
                    existing.isUploading = false
                    existing.uploadError = "Upload returned no path"
                    self.inlineTokens[itemId] = existing
                    self.inlineTokensRevision &+= 1
                    return
                }
                existing.isUploading = false
                existing.uploadError = nil
                switch existing.kind {
                case .image(_, let name, _, let localPrev, let thumb, let w, let h, let sz):
                    existing.kind = .image(
                        path: finalPath,
                        displayName: name,
                        mimeType: AgentComposerItem.guessImageMime(for: finalPath),
                        localPreviewPath: localPrev,
                        thumbnailData: thumb,
                        pixelWidth: w,
                        pixelHeight: h,
                        sizeBytes: sz
                    )
                case .file(_, let name, let sz, let isDir):
                    existing.kind = .file(
                        path: finalPath,
                        displayName: name,
                        sizeBytes: sz,
                        isDirectory: isDir
                    )
                case .pastedText:
                    break
                }
                self.inlineTokens[itemId] = existing
                self.inlineTokensRevision &+= 1
            } catch {
                guard let self, var existing = self.inlineTokens[itemId] else { return }
                existing.isUploading = false
                existing.uploadError = error.nyaDisplayMessage
                self.inlineTokens[itemId] = existing
                self.inlineTokensRevision &+= 1
            }
        }
        return itemId
    }

    // MARK: - Actions, Queue & Interrupt

    /// Primary commercial entry point: sends immediately when idle, steers if requested & supported,
    /// or enqueues into `queuedPrompts` when a turn is currently running or awaiting approval.
    public func submitOrEnqueue(
        store: FleetStore,
        text: String? = nil,
        attachments: [AgentAttachment] = [],
        steer: Bool = false
    ) async {
        attachedStore = store
        let fromComposer = (text == nil && attachments.isEmpty)
        if fromComposer && hasUploadingStagedItems {
            actionError = "Waiting for attachment upload to finish…"
            return
        }
        if fromComposer && hasFailedStagedItems {
            actionError = "Remove failed attachment before sending"
            return
        }

        let capturedStaged = fromComposer ? stagedItems : []
        let rawDraft = text ?? draftText
        if fromComposer {
            draftText = ""
            inlineTokens.removeAll()
            inlineTokensRevision &+= 1
            historyCursor = nil
            stashedDraftBeforeHistory = ""
        }
        await submitPrepared(
            store: store,
            rawDraft: rawDraft,
            stagedItems: capturedStaged,
            explicitAttachments: attachments,
            steer: steer,
            restoreComposerOnError: fromComposer
        )
    }

    /// Submits a pre-captured composer payload (after the caller has synchronously cleared
    /// `draftText` and `inlineTokens` so fast follow-up typing is never lost).
    public func submitPrepared(
        store: FleetStore,
        rawDraft: String,
        stagedItems capturedStaged: [AgentComposerItem],
        explicitAttachments: [AgentAttachment] = [],
        steer: Bool = false,
        restoreComposerOnError: Bool = true
    ) async {
        attachedStore = store
        let tokenLookup = Dictionary(uniqueKeysWithValues: capturedStaged.map { ($0.id, $0) })
        let composed: AgentComposedSubmission
        if capturedStaged.isEmpty {
            composed = AgentComposedSubmission(
                promptText: rawDraft,
                displayText: rawDraft,
                attachments: explicitAttachments,
                referencedItems: []
            )
        } else {
            composed = AgentInlineDraftCodec.composeForSubmission(draft: rawDraft, tokens: tokenLookup)
        }
        let allAttachments = capturedStaged.isEmpty ? explicitAttachments : (composed.attachments + explicitAttachments)

        let trimmed = composed.promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !allAttachments.isEmpty else { return }

        recordHistory(AgentInlineDraftCodec.humanReadableText(from: rawDraft, tokens: tokenLookup))

        let shouldSteerNow = (steer || isSteerMode) && canSteer
        if (isBusy || !state.pendingInteractions.isEmpty) && !shouldSteerNow {
            queuedPrompts.append(AgentQueuedPrompt(
                text: rawDraft,
                attachments: allAttachments,
                stagedItems: capturedStaged
            ))
            isQueuePaused = false
            return
        }

        var pendingRecordId: UUID? = nil
        if !composed.referencedItems.isEmpty {
            let rec = AgentSentPromptRecord(
                sentPromptText: trimmed,
                displayText: composed.displayText,
                items: composed.referencedItems
            )
            pendingRecordId = rec.id
            recordSentPromptMetadata(rec)
        }

        isQueuePaused = false
        let ok = await sendPrompt(
            store: store,
            text: composed.promptText,
            attachments: allAttachments,
            steer: shouldSteerNow,
            optimisticDisplayOverride: composed.displayText,
            recordInHistory: false
        )
        if !ok {
            if let recId = pendingRecordId {
                removeSentPromptMetadata(id: recId)
            }
            if restoreComposerOnError && draftText.isEmpty && inlineTokens.isEmpty {
                for item in capturedStaged {
                    inlineTokens[item.id] = item
                }
                inlineTokensRevision &+= 1
                draftText = rawDraft
            }
        }
    }

    @discardableResult
    public func sendPrompt(
        store: FleetStore,
        text: String? = nil,
        attachments: [AgentAttachment] = [],
        steer: Bool? = nil,
        optimisticDisplayOverride: String? = nil,
        recordInHistory: Bool = true
    ) async -> Bool {
        attachedStore = store
        let rawText = text ?? draftText
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return false }

        let shouldSteer = steer ?? (isSteerMode && canSteer)
        if !shouldSteer && isSending {
            return false
        }

        let clearedDraft = (text == nil)
        let previousDraft = draftText
        if clearedDraft {
            draftText = ""
            historyCursor = nil
            stashedDraftBeforeHistory = ""
        }
        if recordInHistory {
            recordHistory(rawText)
        }

        actionError = nil
        isInterrupting = false
        interruptRequestedAt = nil
        isSending = true
        if !shouldSteer {
            optimisticBaselineUserCount = rootUserMessageCount()
            optimisticBaselineSeq = state.lastSeq
            optimisticPromptId = UUID().uuidString
            optimisticPromptText = optimisticDisplayOverride ?? (trimmed.isEmpty ? "[Attachment]" : rawText)
            turnStartedAt = Date()
        }
        defer { isSending = false }

        do {
            try await store.sendAgentPrompt(
                nodeId: nodeId,
                sessionId: sessionId,
                text: rawText,
                attachments: attachments,
                steer: shouldSteer
            )
            if shouldSteer {
                isSteerMode = false
            }
            return true
        } catch {
            if !shouldSteer {
                clearOptimisticPrompt()
                if state.info?.agent.status != "working" {
                    turnStartedAt = nil
                }
            }
            if clearedDraft && draftText.isEmpty {
                draftText = previousDraft
            }
            actionError = error.nyaDisplayMessage
            return false
        }
    }

    /// Synchronous, double-fire-safe interrupt request (sets `isInterrupting` before yielding).
    public func requestInterrupt(store: FleetStore, subagentNodeId: String? = nil) {
        attachedStore = store
        let isRoot = subagentNodeId == nil || subagentNodeId == "root"
        if isRoot {
            guard canRetryInterrupt else { return }
            isInterrupting = true
            interruptRequestedAt = Date()
            if !queuedPrompts.isEmpty {
                isQueuePaused = true
            }
        }
        Task { @MainActor [weak self, weak store] in
            guard let self, let store else { return }
            await self.cancelTurn(store: store, subagentNodeId: subagentNodeId)
        }
    }

    public func interruptTurn(store: FleetStore, subagentNodeId: String? = nil) async {
        attachedStore = store
        let isRoot = subagentNodeId == nil || subagentNodeId == "root"
        if isRoot {
            guard canRetryInterrupt else { return }
            isInterrupting = true
            interruptRequestedAt = Date()
            if !queuedPrompts.isEmpty {
                isQueuePaused = true
            }
        }
        await cancelTurn(store: store, subagentNodeId: subagentNodeId)
    }

    public func removeQueuedPrompt(id: UUID) {
        queuedPrompts.removeAll(where: { $0.id == id })
        if queuedPrompts.isEmpty {
            isQueuePaused = false
        }
    }

    public func editQueuedPrompt(id: UUID) {
        guard let idx = queuedPrompts.firstIndex(where: { $0.id == id }) else { return }
        let removed = queuedPrompts.remove(at: idx)
        for item in removed.stagedItems {
            inlineTokens[item.id] = item
        }
        inlineTokensRevision &+= 1
        if draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            draftText = removed.text
        } else if !removed.text.isEmpty {
            draftText = removed.text + "\n" + draftText
        }
        historyCursor = nil
        if queuedPrompts.isEmpty {
            isQueuePaused = false
        }
        requestComposerFocus()
    }

    public func clearQueue() {
        queuedPrompts.removeAll()
        isQueuePaused = false
    }

    public func sendQueuedPromptNow(id: UUID, store: FleetStore, asSteer: Bool = false) async {
        attachedStore = store
        guard let idx = queuedPrompts.firstIndex(where: { $0.id == id }) else { return }
        let item = queuedPrompts.remove(at: idx)
        if queuedPrompts.isEmpty {
            isQueuePaused = false
        }
        let lookup = Dictionary(uniqueKeysWithValues: item.stagedItems.map { ($0.id, $0) })
        let composed: AgentComposedSubmission = item.stagedItems.isEmpty
            ? AgentComposedSubmission(promptText: item.text, displayText: item.text, attachments: item.attachments, referencedItems: [])
            : AgentInlineDraftCodec.composeForSubmission(draft: item.text, tokens: lookup)

        if asSteer && canSteer {
            var recId: UUID? = nil
            if !composed.referencedItems.isEmpty {
                let rec = AgentSentPromptRecord(
                    sentPromptText: composed.promptText,
                    displayText: composed.displayText,
                    items: composed.referencedItems
                )
                recId = rec.id
                recordSentPromptMetadata(rec)
            }
            let ok = await sendPrompt(
                store: store,
                text: composed.promptText,
                attachments: composed.attachments,
                steer: true,
                optimisticDisplayOverride: composed.displayText,
                recordInHistory: false
            )
            if !ok {
                if let recId { removeSentPromptMetadata(id: recId) }
                queuedPrompts.insert(item, at: 0)
            }
        } else if !isBusy && !isDrainInFlight && state.pendingInteractions.isEmpty {
            isDrainInFlight = true
            defer { isDrainInFlight = false }
            var recId: UUID? = nil
            if !composed.referencedItems.isEmpty {
                let rec = AgentSentPromptRecord(
                    sentPromptText: composed.promptText,
                    displayText: composed.displayText,
                    items: composed.referencedItems
                )
                recId = rec.id
                recordSentPromptMetadata(rec)
            }
            let ok = await sendPrompt(
                store: store,
                text: composed.promptText,
                attachments: composed.attachments,
                steer: false,
                optimisticDisplayOverride: composed.displayText,
                recordInHistory: false
            )
            if !ok {
                if let recId { removeSentPromptMetadata(id: recId) }
                queuedPrompts.insert(item, at: 0)
                isQueuePaused = true
            }
        } else {
            queuedPrompts.insert(item, at: 0)
        }
    }

    public func resumeQueue(store: FleetStore) {
        attachedStore = store
        isQueuePaused = false
        drainQueueIfReady()
    }

    private func drainQueueIfReady() {
        guard !isDrainInFlight,
              !isQueuePaused,
              !queuedPrompts.isEmpty,
              !isSending,
              !isWorking,
              !isWaiting,
              state.pendingInteractions.isEmpty,
              state.closedReason == nil,
              let store = attachedStore else {
            return
        }
        let serverStatus = state.info?.agent.status ?? "idle"
        guard serverStatus == "done" || serverStatus == "idle" else {
            return
        }

        // Synchronous lock prevents high-priority stream events from double-draining before Task runs.
        isDrainInFlight = true
        let next = queuedPrompts.removeFirst()
        let lookup = Dictionary(uniqueKeysWithValues: next.stagedItems.map { ($0.id, $0) })
        let composed: AgentComposedSubmission = next.stagedItems.isEmpty
            ? AgentComposedSubmission(promptText: next.text, displayText: next.text, attachments: next.attachments, referencedItems: [])
            : AgentInlineDraftCodec.composeForSubmission(draft: next.text, tokens: lookup)

        Task { @MainActor [weak self, weak store] in
            guard let self else { return }
            defer { self.isDrainInFlight = false }
            guard let store else {
                self.queuedPrompts.insert(next, at: 0)
                self.isQueuePaused = true
                return
            }
            var recId: UUID? = nil
            if !composed.referencedItems.isEmpty {
                let rec = AgentSentPromptRecord(
                    sentPromptText: composed.promptText,
                    displayText: composed.displayText,
                    items: composed.referencedItems
                )
                recId = rec.id
                self.recordSentPromptMetadata(rec)
            }
            let ok = await self.sendPrompt(
                store: store,
                text: composed.promptText,
                attachments: composed.attachments,
                steer: false,
                optimisticDisplayOverride: composed.displayText,
                recordInHistory: false
            )
            if !ok {
                if let recId { self.removeSentPromptMetadata(id: recId) }
                self.queuedPrompts.insert(next, at: 0)
                self.isQueuePaused = true
            }
        }
    }

    private func recordHistory(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if sentHistory.last != trimmed {
            sentHistory.append(trimmed)
            if sentHistory.count > 64 {
                sentHistory.removeFirst(sentHistory.count - 64)
            }
        }
    }

    private func rootUserMessageCount() -> Int {
        state.items(forNode: "root").reduce(0) { acc, item in
            if case .message(let m) = item, m.role == .user {
                return acc + 1
            }
            return acc
        }
    }

    private func clearOptimisticPrompt() {
        optimisticPromptId = nil
        optimisticPromptText = nil
        optimisticBaselineUserCount = 0
        optimisticBaselineSeq = 0
    }

    public func respondInteraction(store: FleetStore, reply: InteractionReplyModel) async {
        attachedStore = store
        actionError = nil
        do {
            try await store.respondAgentInteraction(
                nodeId: nodeId,
                sessionId: sessionId,
                reply: reply
            )
            state.pendingInteractions.removeAll(where: { $0.requestId == reply.requestId })
            drainQueueIfReady()
        } catch {
            actionError = error.nyaDisplayMessage
        }
    }

    public func setConfig(store: FleetStore, optionId: String, value: String) async {
        attachedStore = store
        actionError = nil
        let previousValue: String?
        if let idx = state.configOptions.firstIndex(where: { $0.id == optionId }) {
            previousValue = state.configOptions[idx].currentValue
            state.configOptions[idx].currentValue = value
        } else {
            previousValue = nil
        }

        do {
            try await store.setAgentConfig(
                nodeId: nodeId,
                sessionId: sessionId,
                optionId: optionId,
                value: value
            )
        } catch {
            if let prev = previousValue,
               let idx = state.configOptions.firstIndex(where: { $0.id == optionId }) {
                state.configOptions[idx].currentValue = prev
            }
            actionError = error.nyaDisplayMessage
        }
    }

    public func cancelTurn(store: FleetStore, subagentNodeId: String? = nil) async {
        attachedStore = store
        let isRoot = subagentNodeId == nil || subagentNodeId == "root"
        actionError = nil
        do {
            try await store.cancelAgentTurn(
                nodeId: nodeId,
                sessionId: sessionId,
                subagentNodeId: subagentNodeId
            )
            // If the turn already finished before cancel arrived, clear `isInterrupting` immediately.
            if isRoot {
                let st = state.info?.agent.status ?? "idle"
                if st != "working" && st != "waiting" && optimisticPromptText == nil {
                    isInterrupting = false
                    interruptRequestedAt = nil
                }
            }
        } catch {
            if isRoot {
                isInterrupting = false
                interruptRequestedAt = nil
            }
            actionError = error.nyaDisplayMessage
        }
    }

    public func refreshQuota(store: FleetStore) async {
        attachedStore = store
        guard !isRefreshingQuota, let provider = state.info?.provider else { return }
        actionError = nil
        isRefreshingQuota = true
        defer { isRefreshingQuota = false }

        do {
            let updated = try await store.refreshAgentQuota(
                nodeId: nodeId,
                sessionId: sessionId,
                provider: provider
            )
            state.quota = updated
        } catch {
            actionError = error.nyaDisplayMessage
        }
    }

    // MARK: - Stream Event Handlers

    fileprivate func handleSnapshot(_ snapshot: AgentSessionSnapshotModel, generation: UInt64) {
        guard generation == attachGeneration else { return }
        state.apply(snapshot: snapshot)
        if selectedNodeId != "root",
           !state.subagents.contains(where: { $0.nodeId == selectedNodeId }) {
            selectedNodeId = "root"
        }
        reconcileTurnLifecycleAfterStateUpdate()
    }

    fileprivate func handleEvents(epoch: UInt64, events: [SequencedAgentEventModel], generation: UInt64) {
        guard generation == attachGeneration else { return }
        state.apply(epoch: epoch, events: events)
        reconcileTurnLifecycleAfterStateUpdate()
    }

    private func reconcileTurnLifecycleAfterStateUpdate() {
        let serverStatus = state.info?.agent.status ?? "idle"

        // Clear optimistic prompt via monotonic baseline watermark (never wedges on large batches
        // and works identically when sending the same text twice in a row!).
        if optimisticPromptText != nil {
            let confirmedByUserCount = rootUserMessageCount() > optimisticBaselineUserCount
            let confirmedByCompletedSeq = !isSending && state.lastSeq > optimisticBaselineSeq && serverStatus != "working"
            if confirmedByUserCount || confirmedByCompletedSeq {
                clearOptimisticPrompt()
            }
        }

        if serverStatus == "working" {
            if turnStartedAt == nil {
                turnStartedAt = Date()
            }
        } else if serverStatus == "waiting" {
            isSteerMode = false
            isInterrupting = false
            interruptRequestedAt = nil
        } else if serverStatus == "error" {
            isSteerMode = false
            isInterrupting = false
            interruptRequestedAt = nil
            if optimisticPromptText == nil {
                turnStartedAt = nil
            }
            // Pause remaining queue after an error so follow-ups don't fire blindly into a broken turn.
            if !queuedPrompts.isEmpty {
                isQueuePaused = true
            }
        } else {
            isSteerMode = false
            isInterrupting = false
            interruptRequestedAt = nil
            if optimisticPromptText == nil {
                turnStartedAt = nil
            }
            drainQueueIfReady()
        }
    }

    fileprivate func handleClosed(reason: String?, generation: UInt64) {
        guard generation == attachGeneration else { return }
        streamToken = nil
        deinitDetachHandler = nil
        isAttaching = false
        isInterrupting = false
        interruptRequestedAt = nil
        clearOptimisticPrompt()
        turnStartedAt = nil
        state.closedReason = reason ?? "Session closed"
        isSteerMode = false
        if !queuedPrompts.isEmpty {
            isQueuePaused = true
        }
    }

    fileprivate func handleStreamError(message: String, generation: UInt64) {
        guard generation == attachGeneration else { return }
        isInterrupting = false
        interruptRequestedAt = nil
        state.lastError = message
        if !queuedPrompts.isEmpty {
            isQueuePaused = true
        }
    }

    // MARK: - Initial Info Seeding

    private struct WireInfoSeed: Encodable {
        let session_id: String
        let node_id: String
        let provider: AgentProviderKind
        let title: String
        let cwd: String
        let external_session_id: String?
        let agent: AgentWireAgentInfo
        let capabilities: AgentCapabilitiesModel
        let current_model: String?
        let current_mode: String?
        let active_subagents: UInt32
        let pending_interactions: UInt32
        let context_used: UInt64
        let context_window: UInt64
        let labels: [String: String]
        let created_at: Int64
        let last_activity_at: Int64
        let epoch: UInt64
    }

    private static func makeWireInfo(from info: CoreAgentSessionInfo) -> AgentSessionWireInfo? {
        let seed = WireInfoSeed(
            session_id: info.sessionId,
            node_id: info.nodeId,
            provider: info.providerKind,
            title: info.title,
            cwd: info.cwd,
            external_session_id: info.externalSessionId,
            agent: AgentWireAgentInfo(
                status: info.agent.status,
                agentName: info.agent.agentName,
                summary: info.agent.summary,
                updatedAt: info.agent.updatedAt,
                unread: info.agent.unread,
                blockedKind: info.agent.blockedKind,
                progress: info.agent.progress
            ),
            capabilities: info.decodedCapabilities,
            current_model: info.currentModel,
            current_mode: info.currentMode,
            active_subagents: info.activeSubagents,
            pending_interactions: info.pendingInteractions,
            context_used: info.contextUsed,
            context_window: info.contextWindow,
            labels: info.labels,
            created_at: info.createdAt,
            last_activity_at: info.lastActivityAt,
            epoch: info.epoch
        )
        guard let data = try? JSONEncoder().encode(seed) else { return nil }
        return try? JSONDecoder().decode(AgentSessionWireInfo.self, from: data)
    }
}

// MARK: - Coalesced UniFFI Callback Bridge (~30Hz MainActor Delivery)

private final class StreamCallbackBox: AgentSessionStreamCallback, @unchecked Sendable {
    private struct PendingState {
        var epoch: UInt64 = 0
        var events: [SequencedAgentEventModel] = []
        var flushScheduled: Bool = false
        var immediateRequested: Bool = false
    }

    private weak var controller: AgentSessionController?
    private let generation: UInt64
    private let decoder = JSONDecoder()
    private let pendingLock = OSAllocatedUnfairLock(initialState: PendingState())

    /// Coalesces rapid streaming deltas to ~30Hz (33ms) so high-throughput agent output never
    /// starves AppKit/MainActor input processing or triggers beachballs.
    private static let coalesceIntervalNs: UInt64 = 33_000_000

    init(controller: AgentSessionController, generation: UInt64) {
        self.controller = controller
        self.generation = generation
    }

    func onSnapshot(snapshotJson: String, resync: Bool) {
        guard let data = snapshotJson.data(using: .utf8) else { return }
        let gen = generation
        do {
            let decoded = try decoder.decode(AgentSessionSnapshotModel.self, from: data)
            // Drop any buffered deltas superseded by this snapshot.
            pendingLock.withLock { st in
                st.epoch = decoded.info.epoch
                st.events.removeAll(where: { $0.seq <= decoded.seq })
            }
            Task { @MainActor [weak controller] in
                controller?.handleSnapshot(decoded, generation: gen)
            }
        } catch {
            let msg = "Failed to decode agent snapshot: \(error.localizedDescription)"
            Task { @MainActor [weak controller] in
                controller?.handleStreamError(message: msg, generation: gen)
            }
        }
    }

    func onEvents(epoch: UInt64, eventsJson: String) {
        guard let data = eventsJson.data(using: .utf8) else { return }
        let gen = generation
        do {
            let decoded = try decoder.decode([SequencedAgentEventModel].self, from: data)
            guard !decoded.isEmpty else { return }

            let hasUrgent = decoded.contains(where: Self.isUrgentEvent)
            let shouldSchedule: Bool = pendingLock.withLock { st in
                if st.epoch != 0 && st.epoch != epoch {
                    st.events.removeAll(keepingCapacity: true)
                }
                st.epoch = epoch
                Self.appendCoalesced(decoded, into: &st.events)
                if hasUrgent {
                    st.immediateRequested = true
                }
                if !st.flushScheduled {
                    st.flushScheduled = true
                    return true
                }
                return false
            }

            if shouldSchedule {
                scheduleFlush(generation: gen, immediate: hasUrgent)
            }
        } catch {
            let msg = "Failed to decode agent events: \(error.localizedDescription)"
            Task { @MainActor [weak controller] in
                controller?.handleStreamError(message: msg, generation: gen)
            }
        }
    }

    func onClosed(reason: String?) {
        let gen = generation
        let flushed = drainPending()
        Task { @MainActor [weak controller] in
            if !flushed.events.isEmpty {
                controller?.handleEvents(epoch: flushed.epoch, events: flushed.events, generation: gen)
            }
            controller?.handleClosed(reason: reason, generation: gen)
        }
    }

    func onError(message: String) {
        let gen = generation
        let flushed = drainPending()
        Task { @MainActor [weak controller] in
            if !flushed.events.isEmpty {
                controller?.handleEvents(epoch: flushed.epoch, events: flushed.events, generation: gen)
            }
            controller?.handleStreamError(message: message, generation: gen)
        }
    }

    private func scheduleFlush(generation gen: UInt64, immediate: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if !immediate {
                try? await Task.sleep(nanoseconds: Self.coalesceIntervalNs)
            }
            let (epoch, batch, reschedule, nextImmediate) = self.takeBatchForFlush()
            if !batch.isEmpty {
                self.controller?.handleEvents(epoch: epoch, events: batch, generation: gen)
            }
            if reschedule {
                self.scheduleFlush(generation: gen, immediate: nextImmediate)
            }
        }
    }

    private func takeBatchForFlush() -> (epoch: UInt64, events: [SequencedAgentEventModel], reschedule: Bool, immediate: Bool) {
        pendingLock.withLock { st in
            let epoch = st.epoch
            let batch = st.events
            st.events.removeAll(keepingCapacity: true)
            st.flushScheduled = false
            st.immediateRequested = false
            return (epoch, batch, false, false)
        }
    }

    private func drainPending() -> (epoch: UInt64, events: [SequencedAgentEventModel]) {
        pendingLock.withLock { st in
            let epoch = st.epoch
            let batch = st.events
            st.events.removeAll(keepingCapacity: false)
            st.flushScheduled = false
            st.immediateRequested = false
            return (epoch, batch)
        }
    }

    private static func isUrgentEvent(_ seqEv: SequencedAgentEventModel) -> Bool {
        switch seqEv.event {
        case .statusUpdated, .interactionRequested, .interactionResolved, .sessionError, .configOptionsUpdated, .commandsUpdated:
            return true
        case .itemUpsert(let item):
            if case .message(let m) = item, m.role == .user { return true }
            if case .toolCall = item { return true }
            return false
        default:
            return false
        }
    }

    /// Merges consecutive streaming `messageAppend` and `toolOutputAppend` events for the same
    /// item before touching `@MainActor`, collapsing 100 token frames into 1 state mutation.
    private static func appendCoalesced(
        _ incoming: [SequencedAgentEventModel],
        into buffer: inout [SequencedAgentEventModel]
    ) {
        for next in incoming {
            if let last = buffer.last {
                switch (last.event, next.event) {
                case (
                    .messageAppend(let id1, let node1, let role1, let kind1, let d1, let fin1),
                    .messageAppend(let id2, let node2, let role2, let kind2, let d2, let fin2)
                ) where id1 == id2 && node1 == node2 && role1 == role2 && kind1 == kind2 && !fin1:
                    buffer[buffer.count - 1] = SequencedAgentEventModel(
                        seq: next.seq,
                        timestamp: next.timestamp,
                        event: .messageAppend(
                            itemId: id1,
                            nodeId: node1,
                            role: role1,
                            kind: kind1,
                            delta: d1 + d2,
                            finished: fin2
                        )
                    )
                    continue
                case (
                    .toolOutputAppend(let c1, let n1, let d1),
                    .toolOutputAppend(let c2, let n2, let d2)
                ) where c1 == c2 && n1 == n2:
                    buffer[buffer.count - 1] = SequencedAgentEventModel(
                        seq: next.seq,
                        timestamp: next.timestamp,
                        event: .toolOutputAppend(callId: c1, nodeId: n1, delta: d1 + d2)
                    )
                    continue
                default:
                    break
                }
            }
            buffer.append(next)
        }
    }
}
