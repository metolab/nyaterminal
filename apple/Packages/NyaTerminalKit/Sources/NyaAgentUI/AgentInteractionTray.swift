import Foundation
import NyaCore
import SwiftUI

/// Calm, high-contrast TUI inline tray for pending permissions, AskUserQuestion prompts,
/// and plan approvals. Supports 1/2/3 keyboard shortcuts on macOS (when composer is unfocused)
/// and 34pt bordered touch rows on compact iOS viewports.
struct AgentInteractionTray: View {
    let controller: AgentSessionController
    let store: FleetStore
    let isComposerFocused: Bool
    let onOpenFile: (String, Int?) -> Void

    @Environment(\.agentIsCompact) private var isCompact
    @State private var activeIndex: Int = 0

    private var interactions: [PendingInteractionModel] {
        controller.cachedPendingInteractions
    }

    private var activeInteraction: PendingInteractionModel? {
        guard !interactions.isEmpty else { return nil }
        let safeIdx = min(max(activeIndex, 0), interactions.count - 1)
        return interactions[safeIdx]
    }

    var body: some View {
        if let interaction = activeInteraction {
            VStack(alignment: .leading, spacing: isCompact ? 5 : 6) {
                AgentInteractionPanel(
                    interaction: interaction,
                    queuePosition: interactions.count > 1 ? (min(activeIndex + 1, interactions.count), interactions.count) : nil,
                    cwd: controller.cachedCwd,
                    allowDigitShortcuts: !isComposerFocused,
                    onPrevious: {
                        activeIndex = (activeIndex - 1 + interactions.count) % interactions.count
                    },
                    onNext: {
                        activeIndex = (activeIndex + 1) % interactions.count
                    },
                    onOpenFile: onOpenFile,
                    onSubmit: { reply in
                        Task {
                            await controller.respondInteraction(store: store, reply: reply)
                        }
                    }
                )
                .id(interaction.requestId)
            }
            .padding(.horizontal, isCompact ? 10 : 14)
            .padding(.vertical, isCompact ? 8 : 10)
            .background(AgentTheme.panelBackground, in: RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(AgentTheme.hairlineStrong, lineWidth: 1)
            )
            .padding(.horizontal, AgentTheme.horizontalInset(isCompact: isCompact))
            .padding(.bottom, 6)
            .onChange(of: interactions.count) { _, newCount in
                if activeIndex >= newCount {
                    activeIndex = max(0, newCount - 1)
                }
            }
        }
    }
}

private struct AgentInteractionPanel: View {
    let interaction: PendingInteractionModel
    let queuePosition: (Int, Int)?
    let cwd: String?
    let allowDigitShortcuts: Bool
    let onPrevious: () -> Void
    let onNext: () -> Void
    let onOpenFile: (String, Int?) -> Void
    let onSubmit: (InteractionReplyModel) -> Void

    @Environment(\.agentIsCompact) private var isCompact
    @FocusState private var isTrayTextFocused: Bool
    @State private var answers: [String: Set<String>] = [:]
    @State private var freeText: String = ""
    @State private var isSubmitting: Bool = false
    @State private var hoveredOptionId: String? = nil

    private var headerTitle: String {
        switch interaction.kind {
        case .permission:
            if let tool = interaction.toolName, !tool.isEmpty {
                return "PERMISSION · \(tool)"
            }
            return "PERMISSION · \(interaction.title)"
        case .question:
            if let tool = interaction.toolName, !tool.isEmpty {
                return "QUESTION · \(tool)"
            }
            return "QUESTION"
        case .planApproval:
            return "PLAN APPROVAL"
        case .elicitation:
            return "INPUT · \(interaction.title)"
        }
    }

    private var commandPreviewText: String? {
        if let cmd = AgentFormatters.extractPrimaryCommand(from: interaction.toolInputJson) {
            return cmd.count > 1_500 ? String(cmd.prefix(1_500)) + "…" : cmd
        }
        if let raw = interaction.toolInputJson?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           raw != "{}" {
            if raw.utf8.count > 12_000 {
                return String(raw.prefix(1_500)) + "…"
            }
            let pretty = AgentFormatters.prettyJSON(raw)
            return pretty.count > 1_500 ? String(pretty.prefix(1_500)) + "…" : pretty
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: isCompact ? 5 : 6) {
            headerRow

            if let detail = interaction.detail?.trimmingCharacters(in: .whitespacesAndNewlines),
               !detail.isEmpty {
                if interaction.kind == .planApproval || interaction.kind == .elicitation {
                    let maxH: CGFloat = isCompact ? 110 : 145
                    let detailView = AgentMarkdownView(markdown: detail, cwd: cwd, onOpenFile: onOpenFile)
                    ViewThatFits(in: .vertical) {
                        detailView
                        ScrollView(.vertical, showsIndicators: true) {
                            detailView
                        }
                        .frame(height: maxH)
                    }
                    .frame(maxHeight: maxH)
                } else {
                    Text(detail)
                        .font(AgentTheme.mono(isCompact ? 11.5 : 12))
                        .foregroundStyle(AgentTheme.fgSoft)
                        .lineLimit(3)
                        .textSelection(.enabled)
                }
            } else if interaction.kind != .permission && !interaction.title.isEmpty {
                Text(interaction.title)
                    .font(AgentTheme.mono(isCompact ? 11.5 : 12))
                    .foregroundStyle(AgentTheme.fg)
            }

            if let preview = commandPreviewText {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(preview)
                        .font(AgentTheme.mono(11.5))
                        .foregroundStyle(AgentTheme.fg)
                        .lineLimit(3)
                        .fixedSize(horizontal: true, vertical: true)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(AgentTheme.canvasBackground)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(AgentTheme.amber)
                        .frame(width: 2)
                }
            }

            if let diff = interaction.diff {
                AgentDiffView(
                    diff: diff,
                    cwd: cwd,
                    maxHeight: isCompact ? 120 : 165,
                    showFileHeader: true,
                    allowVerticalScroll: true,
                    onOpenFile: onOpenFile
                )
            }

            switch interaction.kind {
            case .permission:
                permissionRows
            case .question:
                questionControls
            case .planApproval, .elicitation:
                approvalRows
            }
        }
    }

    private var headerRow: some View {
        HStack(spacing: 8) {
            Text(headerTitle)
                .font(AgentTheme.mono(isCompact ? 11.5 : 12, weight: .semibold))
                .foregroundStyle(AgentTheme.fg)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 4)

            if let (pos, total) = queuePosition {
                HStack(spacing: 4) {
                    Button(action: onPrevious) {
                        Text("‹")
                            .font(AgentTheme.mono(12, weight: .bold))
                            .foregroundStyle(AgentTheme.fgSoft)
                            .padding(.horizontal, 5)
                    }
                    .buttonStyle(.plain)

                    Text("\(pos)/\(total)")
                        .font(AgentTheme.mono(11))
                        .foregroundStyle(AgentTheme.fgDim)

                    Button(action: onNext) {
                        Text("›")
                            .font(AgentTheme.mono(12, weight: .bold))
                            .foregroundStyle(AgentTheme.fgSoft)
                            .padding(.horizontal, 5)
                    }
                    .buttonStyle(.plain)
                }
            } else {
                Text(isCompact ? "tap" : "1-3 / click")
                    .font(AgentTheme.mono(11))
                    .foregroundStyle(AgentTheme.fgDim)
            }
        }
    }

    // MARK: - Permission Rows

    private var effectivePermissionOptions: [InteractionOptionModel] {
        if !interaction.options.isEmpty {
            return interaction.options
        }
        return [
            InteractionOptionModel(id: "allow", label: "Yes (allow once)", description: "once", style: "allow"),
            InteractionOptionModel(id: "deny", label: "No (deny)", description: "deny", style: "deny"),
        ]
    }

    private var permissionRows: some View {
        let options = effectivePermissionOptions
        return VStack(alignment: .leading, spacing: isCompact ? 4 : 2) {
            ForEach(Array(options.enumerated()), id: \.element.id) { idx, opt in
                let isDeny = isDenyStyle(opt.style)
                selectableRow(
                    index: idx,
                    id: opt.id,
                    label: opt.label,
                    description: opt.description,
                    isFocusedDefault: idx == 0,
                    isDestructive: isDeny
                ) {
                    submit(InteractionReplyModel(
                        requestId: interaction.requestId,
                        selectedOptionId: opt.id,
                        answers: [:],
                        freeText: nil,
                        allow: !isDeny
                    ))
                }
            }
        }
    }

    // MARK: - Plan Approval / Elicitation Rows

    private var effectiveApprovalOptions: [InteractionOptionModel] {
        if !interaction.options.isEmpty {
            return interaction.options
        }
        return [
            InteractionOptionModel(id: "approve", label: "Yes, proceed", description: "approve", style: "approve"),
            InteractionOptionModel(id: "deny", label: "No, revise", description: "deny", style: "deny"),
        ]
    }

    private var approvalRows: some View {
        let options = effectiveApprovalOptions
        return VStack(alignment: .leading, spacing: 5) {
            VStack(alignment: .leading, spacing: isCompact ? 4 : 2) {
                ForEach(Array(options.enumerated()), id: \.element.id) { idx, opt in
                    let isDeny = isDenyStyle(opt.style)
                    selectableRow(
                        index: idx,
                        id: opt.id,
                        label: opt.label,
                        description: opt.description,
                        isFocusedDefault: idx == 0,
                        isDestructive: isDeny
                    ) {
                        let trimmed = freeText.trimmingCharacters(in: .whitespacesAndNewlines)
                        submit(InteractionReplyModel(
                            requestId: interaction.requestId,
                            selectedOptionId: opt.id,
                            answers: [:],
                            freeText: trimmed.isEmpty ? nil : trimmed,
                            allow: !isDeny
                        ))
                    }
                }
            }

            HStack(spacing: 6) {
                Text("›")
                    .font(AgentTheme.mono(12, weight: .bold))
                    .foregroundStyle(AgentTheme.fgDim)
                TextField("Optional note or revision feedback…", text: $freeText)
                    .textFieldStyle(.plain)
                    .font(AgentTheme.mono(11.5))
                    .foregroundStyle(AgentTheme.fg)
                    .focused($isTrayTextFocused)
                    #if os(macOS)
                    .onExitCommand { isTrayTextFocused = false }
                    #endif
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(AgentTheme.canvasBackground)
            .overlay(
                RoundedRectangle(cornerRadius: 3)
                    .stroke(AgentTheme.hairline, lineWidth: 1)
            )
        }
    }

    // MARK: - Question Controls

    private var questionControls: some View {
        let maxQHeight: CGFloat = isCompact ? 160 : 190
        let questionsList = VStack(alignment: .leading, spacing: 8) {
            ForEach(interaction.questions) { q in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        if let header = q.header, !header.isEmpty {
                            Text("[\(header)]")
                                .font(AgentTheme.mono(11, weight: .semibold))
                                .foregroundStyle(AgentTheme.accent)
                        }
                        Text(q.question)
                            .font(AgentTheme.mono(isCompact ? 11.5 : 12, weight: .medium))
                            .foregroundStyle(AgentTheme.fg)
                    }

                    VStack(alignment: .leading, spacing: isCompact ? 4 : 2) {
                        ForEach(Array(q.options.enumerated()), id: \.element.id) { idx, opt in
                            let selected = answers[q.id]?.contains(opt.id) ?? false
                            questionOptionRow(
                                index: idx,
                                question: q,
                                option: opt,
                                isSelected: selected
                            )
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)

        return VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .vertical) {
                questionsList
                ScrollView(.vertical, showsIndicators: true) {
                    questionsList
                }
                .frame(height: maxQHeight)
            }
            .frame(maxHeight: maxQHeight)

            HStack(spacing: 6) {
                HStack(spacing: 6) {
                    Text("›")
                        .font(AgentTheme.mono(12, weight: .bold))
                        .foregroundStyle(AgentTheme.fgDim)
                    TextField("Custom answer or note…", text: $freeText)
                        .textFieldStyle(.plain)
                        .font(AgentTheme.mono(11.5))
                        .foregroundStyle(AgentTheme.fg)
                        .focused($isTrayTextFocused)
                        #if os(macOS)
                        .onExitCommand { isTrayTextFocused = false }
                        #endif
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(AgentTheme.canvasBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 3)
                        .stroke(AgentTheme.hairline, lineWidth: 1)
                )

                Button {
                    let mapped: [String: [String]] = answers.mapValues { Array($0).sorted() }
                    let trimmed = freeText.trimmingCharacters(in: .whitespacesAndNewlines)
                    submit(InteractionReplyModel(
                        requestId: interaction.requestId,
                        selectedOptionId: nil,
                        answers: mapped,
                        freeText: trimmed.isEmpty ? nil : trimmed,
                        allow: true
                    ))
                } label: {
                    Text("Submit")
                        .font(AgentTheme.mono(11.5, weight: .semibold))
                        .foregroundStyle(canSubmitQuestion ? AgentTheme.accent : AgentTheme.fgMuted)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(canSubmitQuestion ? AgentTheme.activeAgentBackground : Color.clear, in: RoundedRectangle(cornerRadius: 3))
                        .overlay(
                            RoundedRectangle(cornerRadius: 3)
                                .stroke(canSubmitQuestion ? AgentTheme.accent : AgentTheme.hairlineStrong, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .disabled(isSubmitting || !canSubmitQuestion)
            }
        }
    }

    private func questionOptionRow(
        index: Int,
        question: InteractionQuestionModel,
        option: InteractionOptionModel,
        isSelected: Bool
    ) -> some View {
        let marker: String = {
            if question.multiSelect {
                return isSelected ? "[x]" : "[ ]"
            }
            return isSelected ? "(●)" : "( )"
        }()

        return Button {
            toggleQuestionOption(question: question, optionId: option.id)
        } label: {
            HStack(spacing: 7) {
                Text(marker)
                    .font(AgentTheme.mono(11.5, weight: .semibold))
                    .foregroundStyle(isSelected ? AgentTheme.accent : AgentTheme.fgDim)

                Text("\(index + 1).")
                    .font(AgentTheme.mono(11.5, weight: .semibold))
                    .foregroundStyle(AgentTheme.accent)

                Text(option.label)
                    .font(AgentTheme.mono(isCompact ? 11.5 : 12, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? AgentTheme.fg : AgentTheme.fgSoft)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if !isCompact, let desc = option.description, !desc.isEmpty {
                    Text(desc)
                        .font(AgentTheme.mono(11))
                        .foregroundStyle(AgentTheme.fgDim)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, isCompact ? 8 : 6)
            .padding(.vertical, isCompact ? 6 : 4)
            .frame(minHeight: isCompact ? 34 : 24, alignment: .leading)
            .background(
                isSelected ? AgentTheme.activeAgentBackground : (isCompact ? AgentTheme.canvasBackground : Color.clear),
                in: RoundedRectangle(cornerRadius: 4)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .stroke(
                        isSelected ? AgentTheme.accent : (isCompact ? AgentTheme.hairline : Color.clear),
                        lineWidth: 1
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Selectable TUI Row Helper

    @ViewBuilder
    private func selectableRow(
        index: Int,
        id: String,
        label: String,
        description: String?,
        isFocusedDefault: Bool,
        isDestructive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let isHovered = hoveredOptionId == id
        let highlighted = isHovered || (hoveredOptionId == nil && isFocusedDefault)

        let button = Button(action: action) {
            HStack(spacing: 8) {
                Text("❯")
                    .font(AgentTheme.mono(11.5, weight: .bold))
                    .foregroundStyle(AgentTheme.accent)
                    .frame(width: 10, alignment: .leading)
                    .opacity(highlighted ? 1 : 0)

                Text("\(index + 1).")
                    .font(AgentTheme.mono(isCompact ? 11.5 : 12, weight: .semibold))
                    .foregroundStyle(isDestructive ? AgentTheme.red : AgentTheme.accent)
                    .frame(width: 16, alignment: .leading)

                Text(label)
                    .font(AgentTheme.mono(isCompact ? 11.5 : 12, weight: highlighted ? .semibold : .regular))
                    .foregroundStyle(isDestructive && highlighted ? AgentTheme.red : (highlighted ? AgentTheme.fg : AgentTheme.fgSoft))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if !isCompact, let desc = description, !desc.isEmpty {
                    Text(desc)
                        .font(AgentTheme.mono(11))
                        .foregroundStyle(AgentTheme.fgDim)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, isCompact ? 8 : 6)
            .padding(.vertical, isCompact ? 6 : 4)
            .frame(minHeight: isCompact ? 34 : 24, alignment: .leading)
            .background(
                rowBackground(highlighted: highlighted),
                in: RoundedRectangle(cornerRadius: 4)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .stroke(rowBorder(highlighted: highlighted), lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isSubmitting)
        #if os(macOS)
        .onHover { hovering in
            hoveredOptionId = hovering ? id : (hoveredOptionId == id ? nil : hoveredOptionId)
        }
        #endif

        #if os(macOS)
        if allowDigitShortcuts && !isTrayTextFocused && index < 9,
           let key = KeyEquivalent("\(index + 1)".first!) as KeyEquivalent? {
            button.keyboardShortcut(key, modifiers: [])
        } else {
            button
        }
        #else
        button
        #endif
    }

    private func rowBackground(highlighted: Bool) -> Color {
        if isCompact {
            return highlighted ? AgentTheme.activeAgentBackground : AgentTheme.canvasBackground
        }
        return highlighted ? AgentTheme.rowHover : Color.clear
    }

    private func rowBorder(highlighted: Bool) -> Color {
        if isCompact {
            return highlighted ? AgentTheme.accent : AgentTheme.hairline
        }
        return Color.clear
    }

    private var canSubmitQuestion: Bool {
        let hasText = !freeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if interaction.questions.isEmpty {
            return hasText
        }
        let hasAnySelection = answers.values.contains(where: { !$0.isEmpty })
        return hasAnySelection || hasText
    }

    private func toggleQuestionOption(question: InteractionQuestionModel, optionId: String) {
        var current = answers[question.id] ?? []
        if question.multiSelect {
            if current.contains(optionId) {
                current.remove(optionId)
            } else {
                current.insert(optionId)
            }
        } else {
            if current.contains(optionId) {
                current.removeAll()
            } else {
                current = [optionId]
            }
        }
        answers[question.id] = current
    }

    private func isDenyStyle(_ style: String?) -> Bool {
        let s = style?.lowercased() ?? ""
        return s == "deny" || s == "reject"
    }

    private func submit(_ reply: InteractionReplyModel) {
        guard !isSubmitting else { return }
        isSubmitting = true
        onSubmit(reply)
    }
}
