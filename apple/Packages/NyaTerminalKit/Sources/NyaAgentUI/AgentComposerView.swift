import Foundation
import NyaCore
import Observation
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import PhotosUI
import UIKit
#endif

/// Commercial-grade TUI bottom composer featuring:
/// - Zero-jump fixed-baseline AppKit `NSTextView` composer on macOS (identical 24pt single-line
///   height across empty placeholder, Latin, CJK PingFang SC, and IME underline), plus native
///   touch/hardware-keyboard input on iOS/iPadOS.
/// - Rich Claude-Code+ attachments: `file`, `image`, and collapsed `Pasted text #N` chips with
///   hover preview popovers (macOS), inline expandable inspection/editing, `@file` autocomplete,
///   `⌘V`/`⇧⌘V` smart paste, drag-and-drop, and system file/image pickers.
/// - Editable Prompt Queue strip, first-class Interrupt (`Esc`/`Ctrl+C`), and Steer (`⌥⏎`).
struct AgentComposerView: View {
    @Bindable var controller: AgentSessionController
    let store: FleetStore
    @Binding var showUsageDrawer: Bool
    #if os(macOS)
    var macFocusHandle: AgentMacComposerFocusHandle? = nil
    #else
    var macFocusHandle: AnyObject? = nil
    #endif
    let onOpenFile: (String, Int?) -> Void
    let onFocusChange: (Bool) -> Void
    let onEscape: () -> Void
    let onNewSession: () -> Void
    let onCloseSession: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.agentIsCompact) private var isCompact

    #if os(iOS)
    @FocusState private var iosFocused: Bool
    @State private var showPhotoPicker: Bool = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    #else
    @State private var macEditorHeight: CGFloat = AgentComposerMetrics.baseEditorHeight
    @State private var isMacIMEComposing: Bool = false
    #endif

    @State private var manualSlashOpen: Bool = false
    @State private var slashHighlightIndex: Int = 0
    @State private var statusLineContainerWidth: CGFloat = 0

    // @file mention autocomplete state
    @State private var mentionDirCache: [String: [AgentFileMentionCandidate]] = [:]
    @State private var mentionLoadingDir: String? = nil
    @State private var mentionHighlightIndex: Int = 0
    @State private var mentionDismissedQuery: String? = nil

    // Unified single .fileImporter state (avoids stacked .fileImporter modifier conflicts)
    @State private var showFileImporter: Bool = false
    @State private var activeImportTypes: [UTType] = [.item]

    // Inline token hover preview & click-to-expand inspector state
    @State private var expandedTokenId: UUID? = nil
    #if os(macOS)
    @State private var hoveredTokenId: UUID? = nil
    @State private var hoveredTokenAnchorX: CGFloat = 0
    @State private var hoverShowTask: Task<Void, Never>? = nil
    @State private var visibleHoverTokenId: UUID? = nil
    #endif

    private var allSlashCommands: [AgentSlashCommand] {
        var list = controller.cachedCommands
        if !list.contains(where: { $0.name.lowercased() == "usage" }) {
            list.insert(
                AgentSlashCommand(
                    name: "usage",
                    description: "Context tokens & 5h/7d quota",
                    argumentHint: nil
                ),
                at: 0
            )
        }
        return list
    }

    private var matchingSlashCommands: [AgentSlashCommand] {
        let text = controller.draftText
        if text.hasPrefix("/"), !text.contains("\n") {
            let withoutSlash = String(text.dropFirst())
            if withoutSlash.contains(" ") { return [] }
            let query = withoutSlash.lowercased()
            if query.isEmpty {
                return Array(allSlashCommands.prefix(8))
            }
            return Array(
                allSlashCommands
                    .filter {
                        $0.name.lowercased().hasPrefix(query)
                            || $0.name.lowercased().contains(query)
                            || $0.description.lowercased().contains(query)
                    }
                    .prefix(8)
            )
        }
        if manualSlashOpen {
            return Array(allSlashCommands.prefix(8))
        }
        return []
    }

    private var sortedConfigOptions: [AgentConfigOption] {
        let priority: (AgentConfigCategory) -> Int = { cat in
            switch cat {
            case .model: return 0
            case .effort: return 1
            case .mode: return 2
            case .other: return 3
            }
        }
        return controller.cachedConfigOptions.enumerated().sorted { lhs, rhs in
            let lp = priority(lhs.element.category)
            let rp = priority(rhs.element.category)
            if lp != rp { return lp < rp }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    private var rawFileMention: (range: Range<String.Index>, query: String)? {
        guard matchingSlashCommands.isEmpty else { return nil }
        return AgentFileMentionParser.activeQuery(in: controller.draftText)
    }

    private var activeFileMention: (range: Range<String.Index>, query: String)? {
        guard let parsed = rawFileMention else { return nil }
        if mentionDismissedQuery == parsed.query { return nil }
        return parsed
    }

    private var matchingFileMentions: [AgentFileMentionCandidate] {
        guard let mention = activeFileMention else { return [] }
        let split = AgentFileMentionParser.splitDirectoryAndFilter(query: mention.query, cwd: controller.cachedCwd)
        let cacheKey = "\(controller.nodeId)::\(split.dirPath)"
        guard let entries = mentionDirCache[cacheKey] else { return [] }
        let filter = split.filter.lowercased()
        let filtered: [AgentFileMentionCandidate]
        if filter.isEmpty {
            filtered = entries
        } else {
            let prefix = entries.filter { $0.name.lowercased().hasPrefix(filter) }
            let contains = entries.filter { !$0.name.lowercased().hasPrefix(filter) && $0.name.lowercased().contains(filter) }
            filtered = prefix + contains
        }
        return Array(filtered.prefix(8))
    }

    private var hasActivePopupMenu: Bool {
        !matchingSlashCommands.isEmpty || !matchingFileMentions.isEmpty
    }

    private var canSubmitDraft: Bool {
        guard controller.cachedClosedReason == nil,
              !controller.hasUploadingStagedItems,
              !controller.hasFailedStagedItems else { return false }
        let hasText = !controller.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasItems = controller.hasReadyStagedItems
        #if os(macOS)
        return hasText || hasItems || isMacIMEComposing
        #else
        return hasText || hasItems
        #endif
    }

    private var willEnqueueOnSubmit: Bool {
        let activeTurn = controller.isWorking || controller.isWaiting || !controller.cachedPendingInteractions.isEmpty
        return activeTurn && !(controller.isSteerMode && controller.canSteer)
    }

    private var placeholderText: String {
        if controller.cachedClosedReason != nil {
            return "Session closed"
        }
        if controller.isInterrupting {
            return "Interrupting turn…"
        }
        if controller.canSteer && controller.isSteerMode {
            return "Steer active turn…"
        }
        if controller.isWorking || controller.isWaiting || !controller.cachedPendingInteractions.isEmpty {
            #if os(macOS)
            if isCompact { return "Queue next message…" }
            return controller.canSteer
                ? "Queue follow-up… (⏎ queue · ⌥⏎ steer · Esc stop)"
                : "Queue follow-up… (⏎ queue · Esc stop)"
            #else
            return "Queue next message…"
            #endif
        }
        #if os(macOS)
        return isCompact ? "Message agent…" : "Message agent… (@file, /usage, ⌘V paste image/file)"
        #else
        return "Message agent… (@file, /usage)"
        #endif
    }

    var body: some View {
        let inset = AgentTheme.horizontalInset(isCompact: isCompact)
        VStack(alignment: .leading, spacing: 0) {
            if !controller.queuedPrompts.isEmpty {
                queueBar
                    .padding(.horizontal, inset)
                    .padding(.bottom, 6)
            }

            if !matchingSlashCommands.isEmpty {
                slashCommandMenu
                    .padding(.horizontal, inset)
                    .padding(.bottom, 6)
            } else if !matchingFileMentions.isEmpty || (activeFileMention != nil && mentionLoadingDir != nil) {
                fileMentionMenu
                    .padding(.horizontal, inset)
                    .padding(.bottom, 6)
            } else if !controller.cachedPromptSuggestions.isEmpty && controller.draftText.isEmpty && controller.stagedItems.isEmpty && !controller.isBusy {
                suggestionStrip
                    .padding(.horizontal, inset)
                    .padding(.bottom, 6)
            }

            if let expandedId = expandedTokenId,
               let expandedItem = controller.inlineTokens[expandedId],
               controller.stagedItems.contains(where: { $0.id == expandedId }) {
                AgentTokenExpandedInspector(
                    item: expandedItem,
                    nodeId: controller.nodeId,
                    cwd: controller.cachedCwd,
                    store: store,
                    allowInlineUnpack: true,
                    allowRemove: true,
                    onInlineUnpack: {
                        expandedTokenId = nil
                        controller.inlinePastedText(id: expandedId)
                    },
                    onOpenFile: onOpenFile,
                    onRemove: {
                        expandedTokenId = nil
                        controller.removeStagedItem(id: expandedId)
                    },
                    onDismiss: {
                        withAnimation(.easeOut(duration: 0.12)) {
                            expandedTokenId = nil
                        }
                    }
                )
                .id(expandedId)
                .padding(.horizontal, inset)
                .padding(.bottom, 6)
                .transition(.opacity)
            }

            #if !os(macOS)
            if !controller.stagedItems.isEmpty {
                AgentIOSInlineTokensStrip(
                    items: controller.stagedItems,
                    expandedItemId: expandedTokenId,
                    onTapItem: { item in
                        withAnimation(.easeOut(duration: 0.12)) {
                            expandedTokenId = (expandedTokenId == item.id) ? nil : item.id
                        }
                    },
                    onRemoveItem: { id in
                        if expandedTokenId == id { expandedTokenId = nil }
                        controller.removeStagedItem(id: id)
                    }
                )
                .padding(.horizontal, inset)
                .padding(.bottom, 6)
            }
            #endif

            // Claude Code inset prompt frame: crisp breathing rules on both ends, never 100%-width slabs.
            VStack(alignment: .leading, spacing: 0) {
                Rectangle()
                    .fill(AgentTheme.hairlineStrong)
                    .frame(height: 1)

                inputRow

                Rectangle()
                    .fill(AgentTheme.hairline)
                    .frame(height: 1)

                statusLine
            }
            .padding(.horizontal, inset)
            .padding(.bottom, isCompact ? 7 : 9)
            #if os(macOS)
            // Direct floating hover preview pinned strictly ABOVE the composer top hairline
            // (clamped to viewport width so wide previews never clip past the right edge!).
            .overlay(alignment: .topLeading) {
                if expandedTokenId == nil,
                   let hoverId = visibleHoverTokenId,
                   let hoveredItem = controller.inlineTokens[hoverId] {
                    let availableW = max(240, statusLineContainerWidth)
                    let cardMaxW = min(410, availableW)
                    let maxX = max(inset, inset + statusLineContainerWidth - cardMaxW)
                    let clampedX = max(inset, min(inset + 20 + hoveredTokenAnchorX - 40, maxX))
                    Color.clear
                        .frame(width: 1, height: 0)
                        .overlay(alignment: .bottomLeading) {
                            AgentTokenHoverPreviewCard(
                                item: hoveredItem,
                                nodeId: controller.nodeId,
                                cwd: controller.cachedCwd,
                                store: store,
                                hintText: hoveredItem.isPastedText
                                    ? "Click inline token to expand / edit"
                                    : "Click inline token to expand",
                                maxWidth: cardMaxW
                            )
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.bottom, 8)
                        }
                        .offset(x: clampedX)
                        .transition(.opacity)
                        .zIndex(60)
                }
            }
            #endif
        }
        .background(AgentTheme.canvasBackground)
        .onChange(of: controller.draftText) { _, _ in
            let activeIds = Set(controller.stagedItems.map(\.id))
            if let exp = expandedTokenId, !activeIds.contains(exp) {
                expandedTokenId = nil
            }
            #if os(macOS)
            if let hov = visibleHoverTokenId, !activeIds.contains(hov) {
                clearInlineHover()
            }
            #endif
        }
        #if os(macOS)
        .onAppear {
            controller.macInlineTokenInserter = { [weak macFocusHandle] item in
                macFocusHandle?.insertInlineTokenAtCaret(item) ?? false
            }
        }
        .onDisappear {
            clearInlineHover()
            controller.macInlineTokenInserter = nil
        }
        #endif
        .onChange(of: matchingSlashCommands.count) { _, newCount in
            if slashHighlightIndex >= newCount {
                slashHighlightIndex = max(0, newCount - 1)
            }
        }
        .onChange(of: matchingFileMentions.count) { _, newCount in
            if mentionHighlightIndex >= newCount {
                mentionHighlightIndex = max(0, newCount - 1)
            }
        }
        .onChange(of: rawFileMention?.query) { _, newRawQuery in
            if newRawQuery == nil {
                mentionDismissedQuery = nil
            } else if let q = newRawQuery {
                if mentionDismissedQuery != q {
                    mentionDismissedQuery = nil
                    mentionHighlightIndex = 0
                    loadMentionDirectoryIfNeeded(for: q)
                }
            }
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: activeImportTypes,
            allowsMultipleSelection: true
        ) { result in
            handleImportedURLs(result)
        }
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: .nyaAgentPasteFileOrImage)) { _ in
            guard controller.cachedClosedReason == nil,
                  macFocusHandle?.textView?.window?.isKeyWindow == true else { return }
            _ = handleMacSmartPaste(allowImageWithText: true)
            controller.requestComposerFocus()
        }
        #elseif os(iOS)
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $selectedPhotoItems,
            maxSelectionCount: 10,
            matching: .images
        )
        .onChange(of: selectedPhotoItems) { _, newItems in
            guard !newItems.isEmpty else { return }
            let captured = newItems
            selectedPhotoItems = []
            handlePickedPhotos(captured)
        }
        .onChange(of: iosFocused) { _, focused in
            onFocusChange(focused)
        }
        .onChange(of: controller.focusRequestNonce) { _, _ in
            iosFocused = true
        }
        #endif
    }

    // MARK: - Prompt Queue Strip

    private var queueBar: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text("QUEUE (\(controller.queuedPrompts.count))")
                    .font(AgentTheme.mono(10.5, weight: .semibold))
                    .foregroundStyle(AgentTheme.accent)

                if controller.isQueuePaused {
                    Text("paused")
                        .font(AgentTheme.mono(10.5, weight: .semibold))
                        .foregroundStyle(AgentTheme.amber)
                }

                Spacer(minLength: 4)

                if controller.isQueuePaused && !controller.isBusy {
                    Button {
                        controller.resumeQueue(store: store)
                    } label: {
                        Text("send next")
                            .font(AgentTheme.mono(10.5, weight: .semibold))
                            .foregroundStyle(AgentTheme.accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .overlay(
                                RoundedRectangle(cornerRadius: 3)
                                    .stroke(AgentTheme.accent.opacity(0.6), lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    controller.clearQueue()
                } label: {
                    Text("clear")
                        .font(AgentTheme.mono(10.5))
                        .foregroundStyle(AgentTheme.fgDim)
                }
                .buttonStyle(.plain)
            }

            ForEach(Array(controller.queuedPrompts.prefix(4).enumerated()), id: \.element.id) { idx, item in
                HStack(spacing: 6) {
                    Text("\(idx + 1).")
                        .font(AgentTheme.mono(11, weight: .semibold))
                        .foregroundStyle(AgentTheme.fgMuted)
                        .frame(width: 16, alignment: .leading)

                    Text(item.displayPreviewText.replacingOccurrences(of: "\n", with: " "))
                        .font(AgentTheme.mono(isCompact ? 11.5 : 12))
                        .foregroundStyle(AgentTheme.fgSoft)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if let badges = item.badgeSummary, !item.displayPreviewText.isEmpty {
                        Text(badges)
                            .font(AgentTheme.mono(10))
                            .foregroundStyle(AgentTheme.accent)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(AgentTheme.activeAgentBackground, in: RoundedRectangle(cornerRadius: 3))
                    }

                    if controller.canSteer {
                        Button {
                            Task {
                                await controller.sendQueuedPromptNow(id: item.id, store: store, asSteer: true)
                            }
                        } label: {
                            Text("steer")
                                .font(AgentTheme.mono(10.5))
                                .foregroundStyle(AgentTheme.orange)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 3)
                                        .stroke(AgentTheme.orange.opacity(0.5), lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        controller.editQueuedPrompt(id: item.id)
                    } label: {
                        Text("edit")
                            .font(AgentTheme.mono(10.5))
                            .foregroundStyle(AgentTheme.fgDim)
                    }
                    .buttonStyle(.plain)

                    Button {
                        controller.removeQueuedPrompt(id: item.id)
                    } label: {
                        Text("×")
                            .font(AgentTheme.mono(12, weight: .bold))
                            .foregroundStyle(AgentTheme.fgDim)
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                }
                .frame(minHeight: isCompact ? 26 : 20)
            }

            if controller.queuedPrompts.count > 4 {
                Text("+ \(controller.queuedPrompts.count - 4) more queued")
                    .font(AgentTheme.mono(10.5))
                    .foregroundStyle(AgentTheme.fgMuted)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(AgentTheme.codeBackground, in: RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(AgentTheme.hairline, lineWidth: 1)
        )
    }

    // MARK: - Input Row

    private var inputRow: some View {
        let baseRowHeight: CGFloat = isCompact ? 28 : AgentComposerMetrics.baseEditorHeight
        let promptColor: Color = {
            if controller.canSteer && controller.isSteerMode { return AgentTheme.claudeWarm }
            if willEnqueueOnSubmit { return AgentTheme.amber }
            return AgentTheme.fg
        }()

        return HStack(alignment: .top, spacing: 8) {
            Text("❯")
                .font(AgentTheme.mono(13.5, weight: .bold))
                .foregroundStyle(promptColor)
                .frame(height: baseRowHeight, alignment: .center)

            #if os(macOS)
            AgentMacTextEditor(
                text: $controller.draftText,
                inlineTokens: controller.inlineTokens,
                inlineTokensRevision: controller.inlineTokensRevision,
                placeholder: placeholderText,
                isDisabled: controller.cachedClosedReason != nil,
                isDark: colorScheme == .dark,
                menuActive: hasActivePopupMenu,
                canSteer: controller.canSteer,
                focusRequestNonce: controller.focusRequestNonce,
                focusHandle: macFocusHandle,
                onFocusChange: onFocusChange,
                onComposingChange: { composing in
                    if isMacIMEComposing != composing { isMacIMEComposing = composing }
                },
                onUserEdit: {
                    controller.noteUserEditedDraft()
                },
                onSubmit: { steer in
                    handleEditorSubmit(steer: steer)
                },
                onEscape: {
                    handleComposerEscape()
                },
                onCtrlC: {
                    if controller.canInterruptCurrentNode && controller.canRetryInterrupt {
                        triggerInterrupt()
                    }
                },
                onMenuMove: { delta in
                    moveActiveMenuSelection(delta: delta)
                },
                onMenuTabComplete: {
                    completeActiveMenuSelection()
                },
                onHistoryStep: { delta in
                    controller.stepPromptHistory(delta: delta)
                },
                onPasteOverride: {
                    handleMacSmartPaste(allowImageWithText: false)
                },
                onPasteFileOrImage: {
                    _ = handleMacSmartPaste(allowImageWithText: true)
                },
                onDropPasteboard: { pb in
                    handleMacDropPasteboard(pb)
                },
                onHoverToken: { tokenId, anchorX in
                    handleInlineTokenHover(tokenId: tokenId, anchorX: anchorX)
                },
                onClickToken: { tokenId in
                    clearInlineHover()
                    withAnimation(.easeOut(duration: 0.12)) {
                        expandedTokenId = (expandedTokenId == tokenId) ? nil : tokenId
                    }
                },
                dynamicHeight: $macEditorHeight
            )
            .frame(height: macEditorHeight)
            #else
            TextField(placeholderText, text: $controller.draftText, axis: .vertical)
                .lineLimit(1...6)
                .textFieldStyle(.plain)
                .font(AgentTheme.mono(13))
                .foregroundStyle(AgentTheme.fg)
                .focused($iosFocused)
                .disabled(controller.cachedClosedReason != nil)
                .frame(minHeight: baseRowHeight, alignment: .center)
            #endif

            HStack(spacing: 4) {
                attachMenuButton(height: baseRowHeight)

                if controller.canSteer {
                    Button {
                        controller.isSteerMode.toggle()
                    } label: {
                        Text("steer")
                            .font(AgentTheme.mono(11, weight: controller.isSteerMode ? .semibold : .regular))
                            .foregroundStyle(controller.isSteerMode ? AgentTheme.claudeWarm : AgentTheme.fgDim)
                            .padding(.horizontal, 6)
                            .frame(height: baseRowHeight)
                            .background(
                                controller.isSteerMode ? AgentTheme.claudeWarm.opacity(0.14) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 4)
                            )
                    }
                    .buttonStyle(.plain)
                    .help("Send guidance into the running turn (⌥⏎)")
                }

                if controller.canInterruptCurrentNode {
                    Button {
                        triggerInterrupt()
                    } label: {
                        HStack(spacing: 4) {
                            Text(controller.isInterrupting && !controller.canRetryInterrupt ? "…" : "■")
                            #if os(macOS)
                            if !isCompact && !(controller.isInterrupting && !controller.canRetryInterrupt) {
                                Text("esc")
                                    .font(AgentTheme.mono(10.5))
                            }
                            #endif
                        }
                        .font(AgentTheme.mono(11, weight: .semibold))
                        .foregroundStyle(AgentTheme.red)
                        .padding(.horizontal, isCompact ? 6 : 7)
                        .frame(minWidth: baseRowHeight, minHeight: baseRowHeight, maxHeight: baseRowHeight)
                        .background(AgentTheme.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                    }
                    .buttonStyle(.plain)
                    .disabled(controller.isInterrupting && !controller.canRetryInterrupt)
                    .help("Interrupt active turn (Esc or Ctrl+C)")
                }

                if isCompact {
                    Button {
                        manualSlashOpen.toggle()
                    } label: {
                        Text("/")
                            .font(AgentTheme.mono(12, weight: .semibold))
                            .foregroundStyle(manualSlashOpen ? AgentTheme.accent : AgentTheme.fgDim)
                            .frame(minWidth: baseRowHeight, minHeight: baseRowHeight, maxHeight: baseRowHeight)
                    }
                    .buttonStyle(.plain)
                    .help("Slash commands")
                }

                if canSubmitDraft || isCompact {
                    Button {
                        submitOrQueue(steer: controller.canSteer && controller.isSteerMode)
                    } label: {
                        Group {
                            if controller.isSending && !willEnqueueOnSubmit {
                                Text("…")
                            } else if controller.canSteer && controller.isSteerMode {
                                Text("↳")
                            } else if willEnqueueOnSubmit {
                                Text("+Q")
                                    .font(AgentTheme.mono(11, weight: .bold))
                            } else {
                                Text("↵")
                            }
                        }
                        .font(AgentTheme.mono(12.5, weight: .semibold))
                        .foregroundStyle(canSubmitDraft ? (willEnqueueOnSubmit ? AgentTheme.amber : AgentTheme.accent) : AgentTheme.fgMuted)
                        .frame(minWidth: baseRowHeight, minHeight: baseRowHeight, maxHeight: baseRowHeight)
                        .padding(.horizontal, willEnqueueOnSubmit ? 4 : 2)
                        .background(
                            canSubmitDraft ? (willEnqueueOnSubmit ? AgentTheme.amber.opacity(0.14) : AgentTheme.activeAgentBackground) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 4)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSubmitDraft)
                    #if os(iOS)
                    .keyboardShortcut(.return, modifiers: .command)
                    #endif
                    .help(willEnqueueOnSubmit ? "Add to queue (⏎)" : "Send (⏎)")
                }
            }
            .frame(height: baseRowHeight, alignment: .center)
        }
        .frame(minHeight: baseRowHeight, alignment: .top)
        .padding(.vertical, isCompact ? 7 : 8)
        #if os(iOS)
        .contentShape(Rectangle())
        .onTapGesture {
            controller.requestComposerFocus()
        }
        #endif
    }

    private func attachMenuButton(height: CGFloat) -> some View {
        Menu {
            Button {
                activeImportTypes = [.item]
                showFileImporter = true
            } label: {
                Label("Attach File…", systemImage: "doc.badge.plus")
            }

            Button {
                #if os(iOS)
                showPhotoPicker = true
                #else
                activeImportTypes = [.image]
                showFileImporter = true
                #endif
            } label: {
                #if os(iOS)
                Label("Attach Photo…", systemImage: "photo.badge.plus")
                #else
                Label("Attach Image…", systemImage: "photo.badge.plus")
                #endif
            }

            Button {
                handleExplicitPasteFromMenu()
            } label: {
                Label("Paste from Clipboard", systemImage: "doc.on.clipboard")
            }
        } label: {
            Text("+")
                .font(AgentTheme.mono(14, weight: .medium))
                .foregroundStyle(AgentTheme.fgDim)
                .frame(minWidth: height, minHeight: height, maxHeight: height)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(controller.cachedClosedReason != nil)
        .help("Attach file, image, or paste from clipboard")
    }

    // MARK: - Single-Line Non-Wrapping Statusline

    private var statusLine: some View {
        let providerLabel = controller.cachedProvider?.rawValue ?? "agent"
        let fontSize: CGFloat = isCompact ? 11 : 11.5
        let phase = controller.liveTurnPhase

        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: isCompact ? 6 : 8) {
                HStack(spacing: isCompact ? 4 : 6) {
                    Text(providerLabel)
                        .font(AgentTheme.mono(fontSize, weight: .bold))
                        .foregroundStyle(AgentTheme.fg)

                    ForEach(sortedConfigOptions) { option in
                        Text("·")
                            .font(AgentTheme.mono(fontSize))
                            .foregroundStyle(AgentTheme.fgMuted)
                        configOptionMenu(option, fontSize: fontSize)
                    }

                    if phase.isActive {
                        Text("·")
                            .font(AgentTheme.mono(fontSize))
                            .foregroundStyle(AgentTheme.fgMuted)
                        statusBadge(for: phase, fontSize: fontSize)
                    }
                }

                Spacer(minLength: isCompact ? 8 : 14)

                HStack(spacing: isCompact ? 4 : 6) {
                    usageToggleButton(fontSize: fontSize)

                    Text("·")
                        .font(AgentTheme.mono(fontSize))
                        .foregroundStyle(AgentTheme.fgMuted)

                    sessionActionsMenu(fontSize: fontSize)
                }
            }
            .frame(minWidth: max(0, statusLineContainerWidth))
            .padding(.top, 5)
        }
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { statusLineContainerWidth = geo.size.width }
                    .onChange(of: geo.size.width) { _, w in
                        if abs(statusLineContainerWidth - w) > 1 {
                            statusLineContainerWidth = w
                        }
                    }
            }
        )
    }

    private func statusBadge(for phase: AgentTurnLivePhase, fontSize: CGFloat) -> some View {
        let (dotColor, label): (Color, String) = {
            switch phase {
            case .interrupting: return (AgentTheme.red, "interrupting")
            case .waitingApproval: return (AgentTheme.amber, "approval")
            case .sending: return (AgentTheme.claudeWarm, "sending")
            case .waitingResponse, .thinking, .runningTool, .responding:
                return (AgentTheme.claudeWarm, "working")
            case .idle: return (AgentTheme.green, "idle")
            }
        }()

        return HStack(spacing: 4) {
            Circle()
                .fill(dotColor)
                .frame(width: 5.5, height: 5.5)
            Text(label)
                .font(AgentTheme.mono(fontSize, weight: .semibold))
                .foregroundStyle(dotColor)
        }
    }

    private func configOptionMenu(_ option: AgentConfigOption, fontSize: CGFloat) -> some View {
        let label = AgentFormatters.compactConfigValueLabel(option)

        return Menu {
            ForEach(option.options) { choice in
                Button {
                    Task {
                        await controller.setConfig(store: store, optionId: option.id, value: choice.value)
                    }
                } label: {
                    if choice.value == option.currentValue {
                        Label(
                            choice.description.map { "\(choice.name) — \($0)" } ?? choice.name,
                            systemImage: "checkmark"
                        )
                    } else {
                        Text(choice.description.map { "\(choice.name) — \($0)" } ?? choice.name)
                    }
                }
            }
        } label: {
            Text(label)
                .font(AgentTheme.mono(fontSize))
                .foregroundStyle(AgentTheme.fgSoft)
                .padding(.horizontal, isCompact ? 2 : 3)
                .padding(.vertical, 1)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(option.name)
    }

    private func usageToggleButton(fontSize: CGFloat) -> some View {
        let usage = controller.cachedUsage
        let buckets = Array((controller.cachedQuota?.buckets ?? []).prefix(2))

        return Button {
            withAnimation(.easeOut(duration: 0.12)) {
                showUsageDrawer.toggle()
            }
        } label: {
            HStack(spacing: 5) {
                if usage.contextWindow > 0 {
                    Text("\(AgentFormatters.tokens(usage.contextUsed))/\(AgentFormatters.tokens(usage.contextWindow))")
                        .foregroundStyle(showUsageDrawer ? AgentTheme.accent : AgentTheme.fgSoft)
                } else if usage.cumulative.totalTokens > 0 {
                    Text("\(AgentFormatters.tokens(usage.cumulative.totalTokens)) tok")
                        .foregroundStyle(showUsageDrawer ? AgentTheme.accent : AgentTheme.fgSoft)
                } else {
                    Text("usage")
                        .foregroundStyle(showUsageDrawer ? AgentTheme.accent : AgentTheme.fgSoft)
                }

                ForEach(buckets) { bucket in
                    let clamped = min(max(bucket.usedFraction, 0), 1)
                    let tag = bucket.window.isEmpty ? bucket.name : bucket.window
                    Text("·")
                        .foregroundStyle(AgentTheme.fgMuted)
                    HStack(spacing: 3) {
                        Text(tag)
                            .foregroundStyle(AgentTheme.fgDim)
                        Text(AgentFormatters.percent(clamped))
                            .fontWeight(.semibold)
                            .foregroundStyle(clamped >= 0.35 ? AgentTheme.meterColor(fraction: clamped) : AgentTheme.fg)
                    }
                }
            }
            .font(AgentTheme.mono(fontSize, weight: showUsageDrawer ? .semibold : .regular))
            .padding(.horizontal, 3)
            .padding(.vertical, 1)
            .background(
                showUsageDrawer ? AgentTheme.activeAgentBackground : Color.clear,
                in: RoundedRectangle(cornerRadius: 3)
            )
        }
        .buttonStyle(.plain)
        .help("Toggle /usage drawer")
    }

    private func sessionActionsMenu(fontSize: CGFloat) -> some View {
        Menu {
            Button {
                onNewSession()
            } label: {
                Label("New Session…", systemImage: "plus")
            }

            Button {
                controller.reattach(store: store)
            } label: {
                Label("Reconnect Stream", systemImage: "arrow.clockwise")
            }

            if controller.capabilities.supportsQuota {
                Button {
                    Task {
                        await controller.refreshQuota(store: store)
                    }
                } label: {
                    Label("Refresh Quota", systemImage: "gauge.with.dots.needle.67percent")
                }
            }

            Divider()

            Button(role: .destructive) {
                onCloseSession()
            } label: {
                Label("Close Session", systemImage: "xmark.circle")
            }
        } label: {
            Text("⋯")
                .font(AgentTheme.mono(fontSize + 1, weight: .bold))
                .foregroundStyle(AgentTheme.fgDim)
                .padding(.horizontal, 3)
                .padding(.vertical, 1)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Session actions")
    }

    // MARK: - Slash Command Dropdown & Prompt Suggestions

    private var slashCommandMenu: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(matchingSlashCommands.enumerated()), id: \.element.id) { idx, cmd in
                if idx > 0 {
                    Rectangle()
                        .fill(AgentTheme.hairline)
                        .frame(height: 1)
                }
                let isSelected = idx == slashHighlightIndex
                Button {
                    applySlashCommand(cmd)
                } label: {
                    HStack(spacing: 10) {
                        Text("/\(cmd.name)")
                            .font(AgentTheme.mono(12, weight: .semibold))
                            .foregroundStyle(AgentTheme.accent)
                            .frame(minWidth: 74, alignment: .leading)

                        Text(cmd.description)
                            .font(AgentTheme.mono(11.5))
                            .foregroundStyle(isSelected ? AgentTheme.fg : AgentTheme.fgSoft)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if !isCompact, let hint = cmd.argumentHint, !hint.isEmpty {
                            Text(hint)
                                .font(AgentTheme.mono(11))
                                .foregroundStyle(AgentTheme.fgMuted)
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, isCompact ? 8 : 5)
                    .frame(minHeight: isCompact ? 34 : 26, alignment: .leading)
                    .background(isSelected ? AgentTheme.activeAgentBackground : Color.clear)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .background(AgentTheme.panelBackground, in: RoundedRectangle(cornerRadius: 4))
        .overlay(
            RoundedRectangle(cornerRadius: 4)
                .stroke(AgentTheme.hairlineStrong, lineWidth: 1)
        )
    }

    private var suggestionStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(controller.cachedPromptSuggestions, id: \.self) { suggestion in
                    Button {
                        Task {
                            await controller.submitOrEnqueue(store: store, text: suggestion)
                        }
                    } label: {
                        Text("› \(suggestion)")
                            .font(AgentTheme.mono(11))
                            .foregroundStyle(AgentTheme.fgSoft)
                            .lineLimit(1)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(AgentTheme.dockBackground, in: RoundedRectangle(cornerRadius: 3))
                            .overlay(
                                RoundedRectangle(cornerRadius: 3)
                                    .stroke(AgentTheme.hairline, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(controller.cachedClosedReason != nil)
                }
            }
        }
    }

    // MARK: - @file Mention Menu

    private var fileMentionMenu: some View {
        let items = matchingFileMentions
        return VStack(alignment: .leading, spacing: 0) {
            if items.isEmpty {
                Text("Loading files…")
                    .font(AgentTheme.mono(11.5))
                    .foregroundStyle(AgentTheme.fgDim)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
            } else {
                ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                    if idx > 0 {
                        Rectangle()
                            .fill(AgentTheme.hairline)
                            .frame(height: 1)
                    }
                    let isSelected = idx == mentionHighlightIndex
                    Button {
                        applyFileMention(item)
                    } label: {
                        HStack(spacing: 8) {
                            Text(item.isDirectory ? "▸" : "@")
                                .font(AgentTheme.mono(11.5, weight: .semibold))
                                .foregroundStyle(item.isDirectory ? AgentTheme.amber : AgentTheme.accent)
                                .frame(width: 12, alignment: .center)

                            Text(item.isDirectory ? "\(item.name)/" : item.name)
                                .font(AgentTheme.mono(12, weight: isSelected ? .semibold : .regular))
                                .foregroundStyle(isSelected ? AgentTheme.fg : AgentTheme.fgSoft)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            if !item.isDirectory, let sz = item.sizeBytes, sz > 0 {
                                Text(AgentComposerItem.formatByteSize(sz))
                                    .font(AgentTheme.mono(10.5))
                                    .foregroundStyle(AgentTheme.fgMuted)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, isCompact ? 8 : 5)
                        .frame(minHeight: isCompact ? 34 : 26, alignment: .leading)
                        .background(isSelected ? AgentTheme.activeAgentBackground : Color.clear)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .background(AgentTheme.panelBackground, in: RoundedRectangle(cornerRadius: 4))
        .overlay(
            RoundedRectangle(cornerRadius: 4)
                .stroke(AgentTheme.hairlineStrong, lineWidth: 1)
        )
    }

    private func loadMentionDirectoryIfNeeded(for query: String) {
        let split = AgentFileMentionParser.splitDirectoryAndFilter(query: query, cwd: controller.cachedCwd)
        let cacheKey = "\(controller.nodeId)::\(split.dirPath)"
        if mentionDirCache[cacheKey] != nil || mentionLoadingDir == cacheKey { return }
        mentionLoadingDir = cacheKey

        let nodeId = controller.nodeId
        let dirPath = split.dirPath
        Task { @MainActor in
            defer {
                if mentionLoadingDir == cacheKey { mentionLoadingDir = nil }
            }
            do {
                let res = try await store.listDir(nodeId: nodeId, path: dirPath)
                let basePath = res.resolvedPath.isEmpty ? dirPath : res.resolvedPath
                let sorted = res.entries
                    .filter { $0.name != "." && $0.name != ".." && $0.name != ".git" }
                    .sorted { lhs, rhs in
                        let lDir = lhs.kind == "dir"
                        let rDir = rhs.kind == "dir"
                        if lDir != rDir { return lDir }
                        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                    }
                    .map { entry in
                        let joined = entry.path.isEmpty
                            ? (basePath.hasSuffix("/") ? (basePath + entry.name) : (basePath + "/" + entry.name))
                            : entry.path
                        let isDir = entry.kind == "dir"
                        return AgentFileMentionCandidate(
                            name: entry.name,
                            fullPath: joined,
                            isDirectory: isDir,
                            sizeBytes: isDir ? nil : Int64(entry.size)
                        )
                    }
                if mentionDirCache.count > 24 {
                    mentionDirCache.removeAll(keepingCapacity: true)
                }
                mentionDirCache[cacheKey] = sorted
            } catch {
                // Do not poison cache on transient RPC errors; next query will retry cleanly.
            }
        }
    }

    private func applyFileMention(_ item: AgentFileMentionCandidate) {
        guard let mention = activeFileMention else { return }
        let split = AgentFileMentionParser.splitDirectoryAndFilter(query: mention.query, cwd: controller.cachedCwd)
        if item.isDirectory {
            let nextToken = "@\(split.relativePrefix)\(item.name)/"
            controller.draftText.replaceSubrange(mention.range, with: nextToken)
            mentionHighlightIndex = 0
            controller.requestComposerFocus()
        } else {
            controller.attachHostPaths([item.fullPath], store: store, replacingRange: mention.range)
            mentionHighlightIndex = 0
            controller.requestComposerFocus()
        }
    }

    #if os(macOS)
    private func clearInlineHover() {
        hoverShowTask?.cancel()
        hoverShowTask = nil
        hoveredTokenId = nil
        if visibleHoverTokenId != nil {
            visibleHoverTokenId = nil
        }
    }

    private func handleInlineTokenHover(tokenId: UUID?, anchorX: CGFloat) {
        hoveredTokenId = tokenId
        hoveredTokenAnchorX = anchorX
        hoverShowTask?.cancel()
        hoverShowTask = nil
        guard let tokenId, expandedTokenId == nil else {
            if visibleHoverTokenId != nil {
                withAnimation(.easeOut(duration: 0.08)) {
                    visibleHoverTokenId = nil
                }
            }
            return
        }
        // Snappy 120ms hover so hovering over `[Image #1]` directly previews the image immediately!
        hoverShowTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled, hoveredTokenId == tokenId, expandedTokenId == nil else { return }
            withAnimation(.easeOut(duration: 0.1)) {
                visibleHoverTokenId = tokenId
            }
        }
    }
    #endif

    // MARK: - Smart Paste, File Importer & Drag-Drop

    private func handleImportedURLs(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls) where !urls.isEmpty:
            controller.ingestClipboardPayload(.localURLs(urls), store: store)
            controller.requestComposerFocus()
        case .failure(let err):
            controller.actionError = err.nyaDisplayMessage
        default:
            break
        }
    }

    private func handleExplicitPasteFromMenu() {
        #if os(macOS)
        if !handleMacSmartPaste(allowImageWithText: true) {
            if let text = NSPasteboard.general.string(forType: .string), !text.isEmpty {
                if AgentComposerItem.shouldCollapsePastedText(text) {
                    controller.addPastedText(text)
                } else {
                    controller.draftText.append(text)
                }
            }
        }
        controller.requestComposerFocus()
        #elseif canImport(UIKit)
        if let pending = store.fileClipboard.beginReadingPayload(
            from: .general,
            allowImageWhenPlainTextPresent: true
        ) {
            Task { @MainActor in
                if let payload = await pending.task.value, !payload.isEmpty {
                    controller.ingestClipboardPayload(payload, store: store)
                } else if let text = UIPasteboard.general.string, !text.isEmpty {
                    if AgentComposerItem.shouldCollapsePastedText(text) {
                        controller.addPastedText(text)
                    } else {
                        controller.draftText.append(text)
                    }
                }
                controller.requestComposerFocus()
            }
            return
        }
        if let text = UIPasteboard.general.string, !text.isEmpty {
            if AgentComposerItem.shouldCollapsePastedText(text) {
                controller.addPastedText(text)
            } else {
                controller.draftText.append(text)
            }
            controller.requestComposerFocus()
        }
        #endif
    }

    #if os(iOS)
    private func handlePickedPhotos(_ items: [PhotosPickerItem]) {
        Task { @MainActor in
            var dataItems: [ClipboardDataItem] = []
            let ts = Int(Date().timeIntervalSince1970)
            for (idx, pickerItem) in items.enumerated() {
                guard let raw = try? await pickerItem.loadTransferable(type: Data.self), !raw.isEmpty else {
                    continue
                }
                let matchedPassthrough = FileClipboardService.passthroughImageTypes.first { entry in
                    pickerItem.supportedContentTypes.contains(entry.type)
                }
                if let passthrough = matchedPassthrough {
                    dataItems.append(ClipboardDataItem(
                        data: raw,
                        fileName: "photo-\(ts)-\(idx + 1).\(passthrough.fileExtension)",
                        isImage: true
                    ))
                } else if let png = AgentComposerItem.transcodeToPNG(raw) {
                    dataItems.append(ClipboardDataItem(
                        data: png,
                        fileName: "photo-\(ts)-\(idx + 1).png",
                        isImage: true
                    ))
                } else {
                    dataItems.append(ClipboardDataItem(
                        data: raw,
                        fileName: "photo-\(ts)-\(idx + 1).jpg",
                        isImage: true
                    ))
                }
            }
            if !dataItems.isEmpty {
                controller.ingestClipboardPayload(.dataItems(dataItems), store: store)
                controller.requestComposerFocus()
            }
        }
    }
    #endif

    #if os(macOS)
    private func handleMacSmartPaste(allowImageWithText: Bool) -> Bool {
        if let payload = store.fileClipboard.readPayload(
            from: .general,
            allowImageWhenPlainTextPresent: allowImageWithText
        ) {
            controller.ingestClipboardPayload(payload, store: store)
            return true
        }
        if let text = NSPasteboard.general.string(forType: .string),
           AgentComposerItem.shouldCollapsePastedText(text) {
            controller.addPastedText(text)
            return true
        }
        return false
    }

    private func handleMacDropPasteboard(_ pasteboard: NSPasteboard) -> Bool {
        if let payload = store.fileClipboard.readPayload(
            from: pasteboard,
            allowImageWhenPlainTextPresent: true
        ) {
            controller.ingestClipboardPayload(payload, store: store)
            controller.requestComposerFocus()
            return true
        }
        let promises = store.fileClipboard.readFilePromises(from: pasteboard)
        if !promises.isEmpty {
            let clipboardSvc = store.fileClipboard
            Task { @MainActor in
                if let payload = await clipboardSvc.receiveFilePromises(promises), !payload.isEmpty {
                    controller.ingestClipboardPayload(payload, store: store)
                    controller.requestComposerFocus()
                }
            }
            return true
        }
        if let text = pasteboard.string(forType: .string),
           AgentComposerItem.shouldCollapsePastedText(text) {
            controller.addPastedText(text)
            controller.requestComposerFocus()
            return true
        }
        return false
    }
    #endif

    // MARK: - Keyboard & Submit Handlers

    private func moveActiveMenuSelection(delta: Int) {
        let cmds = matchingSlashCommands
        if !cmds.isEmpty {
            slashHighlightIndex = (slashHighlightIndex + delta + cmds.count) % cmds.count
            return
        }
        let files = matchingFileMentions
        if !files.isEmpty {
            mentionHighlightIndex = (mentionHighlightIndex + delta + files.count) % files.count
        }
    }

    private func completeActiveMenuSelection() {
        let cmds = matchingSlashCommands
        if !cmds.isEmpty {
            let idx = min(max(slashHighlightIndex, 0), cmds.count - 1)
            applySlashCommand(cmds[idx])
            return
        }
        let files = matchingFileMentions
        if !files.isEmpty {
            let idx = min(max(mentionHighlightIndex, 0), files.count - 1)
            applyFileMention(files[idx])
        }
    }

    private func handleEditorSubmit(steer: Bool) {
        let cmds = matchingSlashCommands
        if !cmds.isEmpty, controller.draftText.hasPrefix("/") {
            let idx = min(max(slashHighlightIndex, 0), cmds.count - 1)
            let chosen = cmds[idx]
            let exact = controller.draftText.trimmingCharacters(in: .whitespaces).lowercased() == "/\(chosen.name.lowercased())"
            if !exact || chosen.name.lowercased() == "usage" {
                applySlashCommand(chosen)
                return
            }
        }
        let files = matchingFileMentions
        if !files.isEmpty {
            let idx = min(max(mentionHighlightIndex, 0), files.count - 1)
            applyFileMention(files[idx])
            return
        }
        submitOrQueue(steer: steer || (controller.canSteer && controller.isSteerMode))
    }

    private func handleComposerEscape() {
        if manualSlashOpen || !matchingSlashCommands.isEmpty {
            manualSlashOpen = false
            if controller.draftText.hasPrefix("/") {
                controller.draftText = ""
            }
            return
        }
        if let mention = activeFileMention {
            mentionDismissedQuery = mention.query
            return
        }
        onEscape()
    }

    private func triggerInterrupt() {
        let targetSubagent = controller.selectedNodeId == "root" ? nil : controller.selectedNodeId
        controller.requestInterrupt(store: store, subagentNodeId: targetSubagent)
    }

    private func applySlashCommand(_ cmd: AgentSlashCommand) {
        manualSlashOpen = false
        slashHighlightIndex = 0
        if cmd.name.lowercased() == "usage" {
            controller.draftText = ""
            withAnimation(.easeOut(duration: 0.12)) {
                showUsageDrawer.toggle()
            }
            return
        }
        if let hint = cmd.argumentHint, !hint.isEmpty {
            controller.draftText = "/\(cmd.name) "
        } else {
            controller.draftText = "/\(cmd.name)"
        }
        controller.requestComposerFocus()
    }

    private func submitOrQueue(steer: Bool) {
        manualSlashOpen = false
        if controller.hasUploadingStagedItems {
            controller.actionError = "Waiting for attachment upload to finish…"
            return
        }
        if controller.hasFailedStagedItems {
            controller.actionError = "Remove failed attachment before sending"
            return
        }
        // Synchronously capture and clear draftText + stagedItems BEFORE launching async Task
        // so fast follow-up keystrokes after Return are never appended to the outgoing message or wiped.
        let rawDraft = controller.draftText
        let capturedStaged = controller.stagedItems
        let trimmed = rawDraft.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.lowercased() == "/usage" && capturedStaged.isEmpty {
            controller.draftText = ""
            controller.noteUserEditedDraft()
            withAnimation(.easeOut(duration: 0.12)) {
                showUsageDrawer.toggle()
            }
            return
        }

        let hasReadyItems = capturedStaged.contains(where: { !$0.isUploading && $0.uploadError == nil })
        guard !trimmed.isEmpty || hasReadyItems else { return }

        expandedTokenId = nil
        #if os(macOS)
        clearInlineHover()
        #endif
        controller.draftText = ""
        controller.inlineTokens.removeAll()
        controller.inlineTokensRevision &+= 1
        controller.noteUserEditedDraft()

        Task {
            await controller.submitPrepared(
                store: store,
                rawDraft: rawDraft,
                stagedItems: capturedStaged,
                steer: steer,
                restoreComposerOnError: true
            )
        }
    }
}
