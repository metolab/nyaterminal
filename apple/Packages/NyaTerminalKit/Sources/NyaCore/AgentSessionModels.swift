import Foundation

// MARK: - Backwards-compatible CoreNodeInfo initializer for existing tests

public extension CoreNodeInfo {
    init(
        nodeId: String,
        displayName: String,
        platform: String,
        isHost: Bool,
        isClient: Bool,
        online: Bool,
        connected: Bool,
        activeCarrier: String?,
        lastSeenUnix: Int64,
        lanEndpoints: [String],
        publicEndpoints: [String],
        labels: [String: String],
        version: String?,
        upgrade: CoreDaemonUpgradeProgress?,
        windows: [CoreWindowInfo]
    ) {
        self.init(
            nodeId: nodeId,
            displayName: displayName,
            platform: platform,
            isHost: isHost,
            isClient: isClient,
            online: online,
            connected: connected,
            activeCarrier: activeCarrier,
            lastSeenUnix: lastSeenUnix,
            lanEndpoints: lanEndpoints,
            publicEndpoints: publicEndpoints,
            labels: labels,
            version: version,
            upgrade: upgrade,
            windows: windows,
            agentSessions: []
        )
    }
}

// MARK: - Selection & Provider Identity

public struct AgentSessionSelection: Hashable, Identifiable, Sendable {
    public let nodeId: String
    public let sessionId: String

    public var id: String { "\(nodeId):\(sessionId)" }

    public init(nodeId: String, sessionId: String) {
        self.nodeId = nodeId
        self.sessionId = sessionId
    }
}

public enum AgentProviderKind: String, CaseIterable, Codable, Identifiable, Sendable {
    case agy
    case claude
    case codex

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .agy: return "Antigravity"
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        }
    }

    public var shortLabel: String {
        switch self {
        case .agy: return "AGY"
        case .claude: return "Claude"
        case .codex: return "Codex"
        }
    }

    public var systemImage: String {
        switch self {
        case .agy: return "sparkles"
        case .claude: return "brain.head.profile"
        case .codex: return "chevron.left.forwardslash.chevron.right"
        }
    }

    public var protocolSummary: String {
        switch self {
        case .agy: return "ACP + Usage + Subagent Transcript"
        case .claude: return "Native Stream-JSON Control"
        case .codex: return "Codex App-Server JSON-RPC"
        }
    }
}

// MARK: - Canonical Wire Models (1:1 with nyaterminal-proto/src/agent_session.rs)

public struct AgentCapabilitiesModel: Codable, Equatable, Sendable {
    public var supportsThinking: Bool
    public var supportsSubagents: Bool
    public var supportsSteer: Bool
    public var supportsRewind: Bool
    public var supportsContextBreakdown: Bool
    public var supportsQuota: Bool
    public var supportsImages: Bool
    public var supportsSlashCommands: Bool
    public var supportsSessionResume: Bool

    public init(
        supportsThinking: Bool = false,
        supportsSubagents: Bool = false,
        supportsSteer: Bool = false,
        supportsRewind: Bool = false,
        supportsContextBreakdown: Bool = false,
        supportsQuota: Bool = false,
        supportsImages: Bool = false,
        supportsSlashCommands: Bool = false,
        supportsSessionResume: Bool = false
    ) {
        self.supportsThinking = supportsThinking
        self.supportsSubagents = supportsSubagents
        self.supportsSteer = supportsSteer
        self.supportsRewind = supportsRewind
        self.supportsContextBreakdown = supportsContextBreakdown
        self.supportsQuota = supportsQuota
        self.supportsImages = supportsImages
        self.supportsSlashCommands = supportsSlashCommands
        self.supportsSessionResume = supportsSessionResume
    }

    enum CodingKeys: String, CodingKey {
        case supportsThinking = "supports_thinking"
        case supportsSubagents = "supports_subagents"
        case supportsSteer = "supports_steer"
        case supportsRewind = "supports_rewind"
        case supportsContextBreakdown = "supports_context_breakdown"
        case supportsQuota = "supports_quota"
        case supportsImages = "supports_images"
        case supportsSlashCommands = "supports_slash_commands"
        case supportsSessionResume = "supports_session_resume"
    }
}

public enum AgentConfigCategory: String, Codable, Equatable, Sendable {
    case model
    case mode
    case effort
    case other
}

public struct AgentConfigChoice: Codable, Equatable, Identifiable, Sendable {
    public var id: String { value }
    public var value: String
    public var name: String
    public var description: String?

    public init(value: String, name: String, description: String? = nil) {
        self.value = value
        self.name = name
        self.description = description
    }
}

public struct AgentConfigOption: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var category: AgentConfigCategory
    public var currentValue: String
    public var options: [AgentConfigChoice]

    public init(
        id: String,
        name: String,
        category: AgentConfigCategory,
        currentValue: String,
        options: [AgentConfigChoice]
    ) {
        self.id = id
        self.name = name
        self.category = category
        self.currentValue = currentValue
        self.options = options
    }

    enum CodingKeys: String, CodingKey {
        case id, name, category, options
        case currentValue = "current_value"
    }
}

public struct AgentSlashCommand: Codable, Equatable, Identifiable, Sendable {
    public var id: String { name }
    public var name: String
    public var description: String
    public var argumentHint: String?

    public init(name: String, description: String, argumentHint: String? = nil) {
        self.name = name
        self.description = description
        self.argumentHint = argumentHint
    }

    enum CodingKeys: String, CodingKey {
        case name, description
        case argumentHint = "argument_hint"
    }
}

public enum AgentAttachmentKind: String, Codable, Equatable, Sendable {
    case file
    case image
}

public struct AgentAttachment: Codable, Equatable, Sendable {
    public var kind: AgentAttachmentKind
    public var path: String
    public var mimeType: String?

    public init(kind: AgentAttachmentKind, path: String, mimeType: String? = nil) {
        self.kind = kind
        self.path = path
        self.mimeType = mimeType
    }

    enum CodingKeys: String, CodingKey {
        case kind, path
        case mimeType = "mime_type"
    }
}

public struct TokenUsageModel: Codable, Equatable, Sendable {
    public var inputTokens: UInt64
    public var outputTokens: UInt64
    public var cachedReadTokens: UInt64
    public var cachedWriteTokens: UInt64
    public var reasoningTokens: UInt64
    public var totalTokens: UInt64

    public init(
        inputTokens: UInt64 = 0,
        outputTokens: UInt64 = 0,
        cachedReadTokens: UInt64 = 0,
        cachedWriteTokens: UInt64 = 0,
        reasoningTokens: UInt64 = 0,
        totalTokens: UInt64 = 0
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedReadTokens = cachedReadTokens
        self.cachedWriteTokens = cachedWriteTokens
        self.reasoningTokens = reasoningTokens
        self.totalTokens = totalTokens
    }

    enum CodingKeys: String, CodingKey {
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
        case cachedReadTokens = "cached_read_tokens"
        case cachedWriteTokens = "cached_write_tokens"
        case reasoningTokens = "reasoning_tokens"
        case totalTokens = "total_tokens"
    }
}

public struct ContextBreakdownItemModel: Codable, Equatable, Identifiable, Sendable {
    public var id: String { category }
    public var category: String
    public var tokens: UInt64

    public init(category: String, tokens: UInt64) {
        self.category = category
        self.tokens = tokens
    }
}

public struct AgentUsageStateModel: Codable, Equatable, Sendable {
    public var contextUsed: UInt64
    public var contextWindow: UInt64
    public var lastTurn: TokenUsageModel
    public var cumulative: TokenUsageModel
    public var costUsd: Double?
    public var breakdown: [ContextBreakdownItemModel]
    public var updatedAt: Int64

    public init(
        contextUsed: UInt64 = 0,
        contextWindow: UInt64 = 0,
        lastTurn: TokenUsageModel = TokenUsageModel(),
        cumulative: TokenUsageModel = TokenUsageModel(),
        costUsd: Double? = nil,
        breakdown: [ContextBreakdownItemModel] = [],
        updatedAt: Int64 = 0
    ) {
        self.contextUsed = contextUsed
        self.contextWindow = contextWindow
        self.lastTurn = lastTurn
        self.cumulative = cumulative
        self.costUsd = costUsd
        self.breakdown = breakdown
        self.updatedAt = updatedAt
    }

    public var contextFillFraction: Double {
        guard contextWindow > 0 else { return 0 }
        return min(max(Double(contextUsed) / Double(contextWindow), 0), 1)
    }

    enum CodingKeys: String, CodingKey {
        case contextUsed = "context_used"
        case contextWindow = "context_window"
        case lastTurn = "last_turn"
        case cumulative
        case costUsd = "cost_usd"
        case breakdown
        case updatedAt = "updated_at"
    }
}

public struct QuotaBucketModel: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var group: String
    public var name: String
    public var window: String
    public var usedFraction: Double
    public var resetTime: String?
    public var detail: String?

    public init(
        id: String,
        group: String,
        name: String,
        window: String,
        usedFraction: Double,
        resetTime: String? = nil,
        detail: String? = nil
    ) {
        self.id = id
        self.group = group
        self.name = name
        self.window = window
        self.usedFraction = usedFraction
        self.resetTime = resetTime
        self.detail = detail
    }

    enum CodingKeys: String, CodingKey {
        case id, group, name, window, detail
        case usedFraction = "used_fraction"
        case resetTime = "reset_time"
    }
}

public struct AgentQuotaStateModel: Codable, Equatable, Sendable {
    public var buckets: [QuotaBucketModel]
    public var creditsSummary: String?
    public var updatedAt: Int64

    public init(buckets: [QuotaBucketModel] = [], creditsSummary: String? = nil, updatedAt: Int64 = 0) {
        self.buckets = buckets
        self.creditsSummary = creditsSummary
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case buckets
        case creditsSummary = "credits_summary"
        case updatedAt = "updated_at"
    }
}

public enum SubagentStatus: String, Codable, Equatable, Sendable {
    case running
    case waiting
    case completed
    case failed
    case cancelled
}

public struct SubagentInfoModel: Codable, Equatable, Identifiable, Sendable {
    public var id: String { nodeId }
    public var nodeId: String
    public var parentNodeId: String
    public var role: String
    public var agentType: String?
    public var title: String?
    public var status: SubagentStatus
    public var summary: String?
    public var toolUses: UInt32
    public var usage: TokenUsageModel?
    public var startedAt: Int64
    public var updatedAt: Int64

    public init(
        nodeId: String,
        parentNodeId: String,
        role: String,
        agentType: String? = nil,
        title: String? = nil,
        status: SubagentStatus = .running,
        summary: String? = nil,
        toolUses: UInt32 = 0,
        usage: TokenUsageModel? = nil,
        startedAt: Int64 = 0,
        updatedAt: Int64 = 0
    ) {
        self.nodeId = nodeId
        self.parentNodeId = parentNodeId
        self.role = role
        self.agentType = agentType
        self.title = title
        self.status = status
        self.summary = summary
        self.toolUses = toolUses
        self.usage = usage
        self.startedAt = startedAt
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case role, title, status, summary, usage
        case nodeId = "node_id"
        case parentNodeId = "parent_node_id"
        case agentType = "agent_type"
        case toolUses = "tool_uses"
        case startedAt = "started_at"
        case updatedAt = "updated_at"
    }
}

public enum ToolCategory: String, Codable, Equatable, Sendable {
    case shell
    case fileRead = "file_read"
    case fileEdit = "file_edit"
    case search
    case web
    case mcp
    case subagent
    case plan
    case question
    case other
}

public enum ToolCallStatus: String, Codable, Equatable, Sendable {
    case pending
    case running
    case waitingApproval = "waiting_approval"
    case completed
    case failed
    case cancelled
}

public struct ToolDiffModel: Codable, Equatable, Sendable {
    public var path: String
    public var oldText: String?
    public var newText: String?
    public var unifiedDiff: String?

    public init(path: String, oldText: String? = nil, newText: String? = nil, unifiedDiff: String? = nil) {
        self.path = path
        self.oldText = oldText
        self.newText = newText
        self.unifiedDiff = unifiedDiff
    }

    enum CodingKeys: String, CodingKey {
        case path
        case oldText = "old_text"
        case newText = "new_text"
        case unifiedDiff = "unified_diff"
    }
}

public enum AgentMessageRole: String, Codable, Equatable, Sendable {
    case user
    case assistant
    case system
}

public enum AgentBlockKind: String, Codable, Equatable, Sendable {
    case text
    case thinking
}

public struct PlanEntryModel: Codable, Equatable, Identifiable, Sendable {
    public var id: String { "\(status):\(content)" }
    public var content: String
    public var status: String
    public var priority: String?

    public init(content: String, status: String, priority: String? = nil) {
        self.content = content
        self.status = status
        self.priority = priority
    }
}

public enum NoticeLevel: String, Codable, Equatable, Sendable {
    case info
    case warning
    case error
}

public enum AgentTimelineItem: Equatable, Identifiable, Sendable {
    case message(MessagePayload)
    case toolCall(ToolCallPayload)
    case plan(PlanPayload)
    case notice(NoticePayload)

    public struct MessagePayload: Codable, Equatable, Sendable {
        public var itemId: String
        public var nodeId: String
        public var role: AgentMessageRole
        public var kind: AgentBlockKind
        public var text: String
        public var streaming: Bool
        public var createdAt: Int64

        public init(
            itemId: String,
            nodeId: String,
            role: AgentMessageRole,
            kind: AgentBlockKind,
            text: String,
            streaming: Bool,
            createdAt: Int64
        ) {
            self.itemId = itemId
            self.nodeId = nodeId
            self.role = role
            self.kind = kind
            self.text = text
            self.streaming = streaming
            self.createdAt = createdAt
        }

        enum CodingKeys: String, CodingKey {
            case role, kind, text, streaming
            case itemId = "item_id"
            case nodeId = "node_id"
            case createdAt = "created_at"
        }
    }

    public struct ToolCallPayload: Codable, Equatable, Sendable {
        public var callId: String
        public var nodeId: String
        public var name: String
        public var title: String
        public var category: ToolCategory
        public var status: ToolCallStatus
        public var inputJson: String?
        public var output: String?
        public var diff: ToolDiffModel?
        public var childNodeId: String?
        public var startedAt: Int64
        public var updatedAt: Int64

        public init(
            callId: String,
            nodeId: String,
            name: String,
            title: String,
            category: ToolCategory,
            status: ToolCallStatus,
            inputJson: String? = nil,
            output: String? = nil,
            diff: ToolDiffModel? = nil,
            childNodeId: String? = nil,
            startedAt: Int64 = 0,
            updatedAt: Int64 = 0
        ) {
            self.callId = callId
            self.nodeId = nodeId
            self.name = name
            self.title = title
            self.category = category
            self.status = status
            self.inputJson = inputJson
            self.output = output
            self.diff = diff
            self.childNodeId = childNodeId
            self.startedAt = startedAt
            self.updatedAt = updatedAt
        }

        enum CodingKeys: String, CodingKey {
            case name, title, category, status, output, diff
            case callId = "call_id"
            case nodeId = "node_id"
            case inputJson = "input_json"
            case childNodeId = "child_node_id"
            case startedAt = "started_at"
            case updatedAt = "updated_at"
        }
    }

    public struct PlanPayload: Codable, Equatable, Sendable {
        public var itemId: String
        public var nodeId: String
        public var entries: [PlanEntryModel]
        public var updatedAt: Int64

        public init(itemId: String, nodeId: String, entries: [PlanEntryModel], updatedAt: Int64 = 0) {
            self.itemId = itemId
            self.nodeId = nodeId
            self.entries = entries
            self.updatedAt = updatedAt
        }

        enum CodingKeys: String, CodingKey {
            case entries
            case itemId = "item_id"
            case nodeId = "node_id"
            case updatedAt = "updated_at"
        }
    }

    public struct NoticePayload: Codable, Equatable, Sendable {
        public var itemId: String
        public var nodeId: String
        public var level: NoticeLevel
        public var text: String
        public var createdAt: Int64

        public init(itemId: String, nodeId: String, level: NoticeLevel, text: String, createdAt: Int64 = 0) {
            self.itemId = itemId
            self.nodeId = nodeId
            self.level = level
            self.text = text
            self.createdAt = createdAt
        }

        enum CodingKeys: String, CodingKey {
            case level, text
            case itemId = "item_id"
            case nodeId = "node_id"
            case createdAt = "created_at"
        }
    }

    public var id: String {
        switch self {
        case .message(let m): return m.itemId
        case .toolCall(let t): return t.callId
        case .plan(let p): return p.itemId
        case .notice(let n): return n.itemId
        }
    }

    public var nodeId: String {
        switch self {
        case .message(let m): return m.nodeId
        case .toolCall(let t): return t.nodeId
        case .plan(let p): return p.nodeId
        case .notice(let n): return n.nodeId
        }
    }
}

extension AgentTimelineItem: Codable {
    enum CodingKeys: String, CodingKey {
        case message
        case toolCall = "tool_call"
        case plan
        case notice
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let m = try c.decodeIfPresent(MessagePayload.self, forKey: .message) {
            self = .message(m)
        } else if let t = try c.decodeIfPresent(ToolCallPayload.self, forKey: .toolCall) {
            self = .toolCall(t)
        } else if let p = try c.decodeIfPresent(PlanPayload.self, forKey: .plan) {
            self = .plan(p)
        } else if let n = try c.decodeIfPresent(NoticePayload.self, forKey: .notice) {
            self = .notice(n)
        } else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Unknown AgentTimelineItem variant")
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .message(let m): try c.encode(m, forKey: .message)
        case .toolCall(let t): try c.encode(t, forKey: .toolCall)
        case .plan(let p): try c.encode(p, forKey: .plan)
        case .notice(let n): try c.encode(n, forKey: .notice)
        }
    }
}

public enum InteractionKind: String, Codable, Equatable, Sendable {
    case permission
    case question
    case planApproval = "plan_approval"
    case elicitation
}

public struct InteractionOptionModel: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var label: String
    public var description: String?
    public var style: String?

    public init(id: String, label: String, description: String? = nil, style: String? = nil) {
        self.id = id
        self.label = label
        self.description = description
        self.style = style
    }
}

public struct InteractionQuestionModel: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var header: String?
    public var question: String
    public var multiSelect: Bool
    public var options: [InteractionOptionModel]

    public init(
        id: String,
        header: String? = nil,
        question: String,
        multiSelect: Bool = false,
        options: [InteractionOptionModel] = []
    ) {
        self.id = id
        self.header = header
        self.question = question
        self.multiSelect = multiSelect
        self.options = options
    }

    enum CodingKeys: String, CodingKey {
        case id, header, question, options
        case multiSelect = "multi_select"
    }
}

public struct PendingInteractionModel: Codable, Equatable, Identifiable, Sendable {
    public var id: String { requestId }
    public var requestId: String
    public var nodeId: String
    public var kind: InteractionKind
    public var title: String
    public var detail: String?
    public var toolName: String?
    public var toolInputJson: String?
    public var diff: ToolDiffModel?
    public var options: [InteractionOptionModel]
    public var questions: [InteractionQuestionModel]
    public var createdAt: Int64

    public init(
        requestId: String,
        nodeId: String = "root",
        kind: InteractionKind,
        title: String,
        detail: String? = nil,
        toolName: String? = nil,
        toolInputJson: String? = nil,
        diff: ToolDiffModel? = nil,
        options: [InteractionOptionModel] = [],
        questions: [InteractionQuestionModel] = [],
        createdAt: Int64 = 0
    ) {
        self.requestId = requestId
        self.nodeId = nodeId
        self.kind = kind
        self.title = title
        self.detail = detail
        self.toolName = toolName
        self.toolInputJson = toolInputJson
        self.diff = diff
        self.options = options
        self.questions = questions
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case kind, title, detail, diff, options, questions
        case requestId = "request_id"
        case nodeId = "node_id"
        case toolName = "tool_name"
        case toolInputJson = "tool_input_json"
        case createdAt = "created_at"
    }
}

public struct InteractionReplyModel: Codable, Equatable, Sendable {
    public var requestId: String
    public var selectedOptionId: String?
    public var answers: [String: [String]]
    public var freeText: String?
    public var allow: Bool

    public init(
        requestId: String,
        selectedOptionId: String? = nil,
        answers: [String: [String]] = [:],
        freeText: String? = nil,
        allow: Bool = true
    ) {
        self.requestId = requestId
        self.selectedOptionId = selectedOptionId
        self.answers = answers
        self.freeText = freeText
        self.allow = allow
    }

    enum CodingKeys: String, CodingKey {
        case answers, allow
        case requestId = "request_id"
        case selectedOptionId = "selected_option_id"
        case freeText = "free_text"
    }
}

public struct AgentWireAgentInfo: Codable, Equatable, Sendable {
    public var status: String
    public var agentName: String?
    public var summary: String?
    public var updatedAt: Int64
    public var unread: Bool
    public var blockedKind: String?
    public var progress: UInt8?

    public init(
        status: String = "idle",
        agentName: String? = nil,
        summary: String? = nil,
        updatedAt: Int64 = 0,
        unread: Bool = false,
        blockedKind: String? = nil,
        progress: UInt8? = nil
    ) {
        self.status = status
        self.agentName = agentName
        self.summary = summary
        self.updatedAt = updatedAt
        self.unread = unread
        self.blockedKind = blockedKind
        self.progress = progress
    }

    enum CodingKeys: String, CodingKey {
        case status, summary, unread, progress
        case agentName = "agent_name"
        case updatedAt = "updated_at"
        case blockedKind = "blocked_kind"
    }
}

public struct AgentSessionWireInfo: Codable, Equatable, Sendable {
    public var sessionId: String
    public var nodeId: String
    public var provider: AgentProviderKind
    public var title: String
    public var cwd: String
    public var externalSessionId: String?
    public var agent: AgentWireAgentInfo
    public var capabilities: AgentCapabilitiesModel
    public var currentModel: String?
    public var currentMode: String?
    public var activeSubagents: UInt32
    public var pendingInteractions: UInt32
    public var contextUsed: UInt64
    public var contextWindow: UInt64
    public var labels: [String: String]
    public var createdAt: Int64
    public var lastActivityAt: Int64
    public var epoch: UInt64

    enum CodingKeys: String, CodingKey {
        case provider, title, cwd, agent, capabilities, labels, epoch
        case sessionId = "session_id"
        case nodeId = "node_id"
        case externalSessionId = "external_session_id"
        case currentModel = "current_model"
        case currentMode = "current_mode"
        case activeSubagents = "active_subagents"
        case pendingInteractions = "pending_interactions"
        case contextUsed = "context_used"
        case contextWindow = "context_window"
        case createdAt = "created_at"
        case lastActivityAt = "last_activity_at"
    }
}

public struct AgentSessionSnapshotModel: Codable, Equatable, Sendable {
    public var info: AgentSessionWireInfo
    public var seq: UInt64
    public var items: [AgentTimelineItem]
    public var subagents: [SubagentInfoModel]
    public var pendingInteractions: [PendingInteractionModel]
    public var configOptions: [AgentConfigOption]
    public var commands: [AgentSlashCommand]
    public var usage: AgentUsageStateModel
    public var quota: AgentQuotaStateModel?
    public var promptSuggestions: [String]

    enum CodingKeys: String, CodingKey {
        case info, seq, items, subagents, commands, usage, quota
        case pendingInteractions = "pending_interactions"
        case configOptions = "config_options"
        case promptSuggestions = "prompt_suggestions"
    }
}

public struct SequencedAgentEventModel: Codable, Equatable, Sendable {
    public var seq: UInt64
    public var timestamp: Int64
    public var event: AgentEventKindModel

    public init(seq: UInt64, timestamp: Int64, event: AgentEventKindModel) {
        self.seq = seq
        self.timestamp = timestamp
        self.event = event
    }
}

public enum AgentEventKindModel: Equatable, Sendable {
    case itemUpsert(AgentTimelineItem)
    case messageAppend(itemId: String, nodeId: String, role: AgentMessageRole, kind: AgentBlockKind, delta: String, finished: Bool)
    case toolOutputAppend(callId: String, nodeId: String, delta: String)
    case subagentUpsert(SubagentInfoModel)
    case interactionRequested(PendingInteractionModel)
    case interactionResolved(requestId: String)
    case usageUpdated(AgentUsageStateModel)
    case quotaUpdated(AgentQuotaStateModel)
    case configOptionsUpdated([AgentConfigOption])
    case commandsUpdated([AgentSlashCommand])
    case statusUpdated(agent: AgentWireAgentInfo, title: String?, externalSessionId: String?)
    case promptSuggestionsUpdated([String])
    case sessionError(message: String)
}

extension AgentEventKindModel: Codable {
    enum CodingKeys: String, CodingKey {
        case itemUpsert = "item_upsert"
        case messageAppend = "message_append"
        case toolOutputAppend = "tool_output_append"
        case subagentUpsert = "subagent_upsert"
        case interactionRequested = "interaction_requested"
        case interactionResolved = "interaction_resolved"
        case usageUpdated = "usage_updated"
        case quotaUpdated = "quota_updated"
        case configOptionsUpdated = "config_options_updated"
        case commandsUpdated = "commands_updated"
        case statusUpdated = "status_updated"
        case promptSuggestionsUpdated = "prompt_suggestions_updated"
        case sessionError = "session_error"
    }

    private struct MessageAppendBody: Codable {
        let item_id: String
        let node_id: String
        let role: AgentMessageRole
        let kind: AgentBlockKind
        let delta: String
        let finished: Bool
    }
    private struct ToolOutputAppendBody: Codable {
        let call_id: String
        let node_id: String
        let delta: String
    }
    private struct InteractionResolvedBody: Codable { let request_id: String }
    private struct StatusUpdatedBody: Codable {
        let agent: AgentWireAgentInfo
        let title: String?
        let external_session_id: String?
    }
    private struct SessionErrorBody: Codable { let message: String }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let v = try c.decodeIfPresent(AgentTimelineItem.self, forKey: .itemUpsert) {
            self = .itemUpsert(v)
        } else if let v = try c.decodeIfPresent(MessageAppendBody.self, forKey: .messageAppend) {
            self = .messageAppend(itemId: v.item_id, nodeId: v.node_id, role: v.role, kind: v.kind, delta: v.delta, finished: v.finished)
        } else if let v = try c.decodeIfPresent(ToolOutputAppendBody.self, forKey: .toolOutputAppend) {
            self = .toolOutputAppend(callId: v.call_id, nodeId: v.node_id, delta: v.delta)
        } else if let v = try c.decodeIfPresent(SubagentInfoModel.self, forKey: .subagentUpsert) {
            self = .subagentUpsert(v)
        } else if let v = try c.decodeIfPresent(PendingInteractionModel.self, forKey: .interactionRequested) {
            self = .interactionRequested(v)
        } else if let v = try c.decodeIfPresent(InteractionResolvedBody.self, forKey: .interactionResolved) {
            self = .interactionResolved(requestId: v.request_id)
        } else if let v = try c.decodeIfPresent(AgentUsageStateModel.self, forKey: .usageUpdated) {
            self = .usageUpdated(v)
        } else if let v = try c.decodeIfPresent(AgentQuotaStateModel.self, forKey: .quotaUpdated) {
            self = .quotaUpdated(v)
        } else if let v = try c.decodeIfPresent([AgentConfigOption].self, forKey: .configOptionsUpdated) {
            self = .configOptionsUpdated(v)
        } else if let v = try c.decodeIfPresent([AgentSlashCommand].self, forKey: .commandsUpdated) {
            self = .commandsUpdated(v)
        } else if let v = try c.decodeIfPresent(StatusUpdatedBody.self, forKey: .statusUpdated) {
            self = .statusUpdated(agent: v.agent, title: v.title, externalSessionId: v.external_session_id)
        } else if let v = try c.decodeIfPresent([String].self, forKey: .promptSuggestionsUpdated) {
            self = .promptSuggestionsUpdated(v)
        } else if let v = try c.decodeIfPresent(SessionErrorBody.self, forKey: .sessionError) {
            self = .sessionError(message: v.message)
        } else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Unknown AgentEventKind variant")
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .itemUpsert(let v): try c.encode(v, forKey: .itemUpsert)
        case .messageAppend(let itemId, let nodeId, let role, let kind, let delta, let finished):
            try c.encode(MessageAppendBody(item_id: itemId, node_id: nodeId, role: role, kind: kind, delta: delta, finished: finished), forKey: .messageAppend)
        case .toolOutputAppend(let callId, let nodeId, let delta):
            try c.encode(ToolOutputAppendBody(call_id: callId, node_id: nodeId, delta: delta), forKey: .toolOutputAppend)
        case .subagentUpsert(let v): try c.encode(v, forKey: .subagentUpsert)
        case .interactionRequested(let v): try c.encode(v, forKey: .interactionRequested)
        case .interactionResolved(let requestId): try c.encode(InteractionResolvedBody(request_id: requestId), forKey: .interactionResolved)
        case .usageUpdated(let v): try c.encode(v, forKey: .usageUpdated)
        case .quotaUpdated(let v): try c.encode(v, forKey: .quotaUpdated)
        case .configOptionsUpdated(let v): try c.encode(v, forKey: .configOptionsUpdated)
        case .commandsUpdated(let v): try c.encode(v, forKey: .commandsUpdated)
        case .statusUpdated(let agent, let title, let ext):
            try c.encode(StatusUpdatedBody(agent: agent, title: title, external_session_id: ext), forKey: .statusUpdated)
        case .promptSuggestionsUpdated(let v): try c.encode(v, forKey: .promptSuggestionsUpdated)
        case .sessionError(let message): try c.encode(SessionErrorBody(message: message), forKey: .sessionError)
        }
    }
}

// MARK: - Pure Event Folding Reducer

public struct AgentSessionViewState: Equatable, Sendable {
    public var info: AgentSessionWireInfo?
    public var epoch: UInt64 = 0
    public var lastSeq: UInt64 = 0
    public var items: [AgentTimelineItem] = []
    public var subagents: [SubagentInfoModel] = []
    public var pendingInteractions: [PendingInteractionModel] = []
    public var configOptions: [AgentConfigOption] = []
    public var commands: [AgentSlashCommand] = []
    public var usage: AgentUsageStateModel = AgentUsageStateModel()
    public var quota: AgentQuotaStateModel?
    public var promptSuggestions: [String] = []
    public var lastError: String?
    public var closedReason: String?

    public init() {}

    public mutating func apply(snapshot: AgentSessionSnapshotModel) {
        self.info = snapshot.info
        self.epoch = snapshot.info.epoch
        self.lastSeq = snapshot.seq
        self.items = snapshot.items
        self.subagents = snapshot.subagents
        self.pendingInteractions = snapshot.pendingInteractions
        self.configOptions = snapshot.configOptions
        self.commands = snapshot.commands
        self.usage = snapshot.usage
        self.quota = snapshot.quota
        self.promptSuggestions = snapshot.promptSuggestions
        self.closedReason = nil
    }

    public mutating func apply(epoch: UInt64, events: [SequencedAgentEventModel]) {
        if self.epoch != 0 && epoch != self.epoch {
            return
        }
        self.epoch = epoch
        for seqEv in events {
            guard seqEv.seq > lastSeq else { continue }
            lastSeq = seqEv.seq
            applySingle(seqEv.event, timestamp: seqEv.timestamp)
        }
    }

    public func items(forNode nodeId: String) -> [AgentTimelineItem] {
        items.filter { $0.nodeId == nodeId }
    }

    public func childSubagents(of parentNodeId: String) -> [SubagentInfoModel] {
        subagents.filter { $0.parentNodeId == parentNodeId }
    }

    private mutating func applySingle(_ ev: AgentEventKindModel, timestamp: Int64) {
        switch ev {
        case .itemUpsert(let item):
            if let idx = items.firstIndex(where: { $0.id == item.id }) {
                items[idx] = item
            } else {
                items.append(item)
            }
        case .messageAppend(let itemId, let nodeId, let role, let kind, let delta, let finished):
            if let idx = items.firstIndex(where: { $0.id == itemId }),
               case .message(var payload) = items[idx] {
                payload.text.append(delta)
                payload.streaming = !finished
                items[idx] = .message(payload)
            } else {
                items.append(.message(.init(
                    itemId: itemId,
                    nodeId: nodeId,
                    role: role,
                    kind: kind,
                    text: delta,
                    streaming: !finished,
                    createdAt: timestamp
                )))
            }
        case .toolOutputAppend(let callId, _, let delta):
            if let idx = items.firstIndex(where: { $0.id == callId }),
               case .toolCall(var payload) = items[idx] {
                payload.output = (payload.output ?? "") + delta
                payload.updatedAt = timestamp
                items[idx] = .toolCall(payload)
            }
        case .subagentUpsert(let sub):
            if let idx = subagents.firstIndex(where: { $0.nodeId == sub.nodeId }) {
                subagents[idx] = sub
            } else {
                subagents.append(sub)
            }
        case .interactionRequested(let req):
            pendingInteractions.removeAll(where: { $0.requestId == req.requestId })
            pendingInteractions.append(req)
        case .interactionResolved(let requestId):
            pendingInteractions.removeAll(where: { $0.requestId == requestId })
        case .usageUpdated(let u):
            usage = u
            if var cur = info {
                cur.contextUsed = u.contextUsed
                if u.contextWindow > 0 { cur.contextWindow = u.contextWindow }
                info = cur
            }
        case .quotaUpdated(let q):
            quota = q
        case .configOptionsUpdated(let opts):
            configOptions = opts
        case .commandsUpdated(let cmds):
            commands = cmds
        case .statusUpdated(let agent, let title, let extId):
            if var cur = info {
                cur.agent = agent
                if let title, !title.isEmpty { cur.title = title }
                if let extId, !extId.isEmpty { cur.externalSessionId = extId }
                info = cur
            }
        case .promptSuggestionsUpdated(let list):
            promptSuggestions = list
        case .sessionError(let msg):
            lastError = msg
        }
    }
}

public extension CoreAgentSessionInfo {
    var providerKind: AgentProviderKind {
        AgentProviderKind(rawValue: provider.lowercased()) ?? .agy
    }

    var decodedCapabilities: AgentCapabilitiesModel {
        guard let data = capabilitiesJson.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(AgentCapabilitiesModel.self, from: data) else {
            return AgentCapabilitiesModel()
        }
        return decoded
    }
}

public func sidebarDotState(for session: CoreAgentSessionInfo) -> SidebarAgentDotState {
    switch session.agent.status {
    case "error": return .error
    case "waiting": return .waiting
    case "done": return session.agent.unread ? .done : .idle
    case "working": return .working
    default: return .idle
    }
}
