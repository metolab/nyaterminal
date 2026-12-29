import Foundation
import SwiftUI

/// Cross-platform composer line-height & sizing constants shared across macOS & iOS.
enum AgentComposerMetrics {
    static let singleLineHeight: CGFloat = 20
    static let baseEditorHeight: CGFloat = 24
    static let maxEditorHeight: CGFloat = 144
    static let baselineOffset: CGFloat = 1.5
}

#if os(macOS)
import AppKit
import NyaCore
import os

public extension Notification.Name {
    static let nyaAgentPasteFileOrImage = Notification.Name("moe.lyn.nyaterminal.agent.pasteFileOrImage")
}

/// Lightweight handle connecting `AgentMacTextEditor` and `AgentMacSurfaceFocusBridge`
/// so click-anywhere-to-focus and type-anywhere-to-focus target the exact composer view
/// for the active `NyaAgentSurface` without cross-window or sidebar interference.
@MainActor
final class AgentMacComposerFocusHandle {
    weak var textView: TUIInputTextView?

    static func isInsideListControl(_ responder: NSResponder?) -> Bool {
        var cur = responder as? NSView
        while let v = cur {
            if v is NSTableView || v is NSOutlineView { return true }
            cur = v.superview
        }
        return false
    }

    /// Inserts an inline token pill directly at the current caret position inside `TUIInputTextView`
    /// (preserving cursor context when pasting images/files/long text in the middle of a prompt).
    @discardableResult
    func insertInlineTokenAtCaret(_ item: AgentComposerItem) -> Bool {
        guard let tv = textView else { return false }
        tv.insertInlineTokenAtCurrentSelection(item)
        return true
    }

    func focusComposerIfAllowed(allowOverridingList: Bool = true) {
        guard let tv = textView,
              let window = tv.window,
              window.isKeyWindow,
              window.attachedSheet == nil,
              NSApp.modalWindow == nil,
              tv.isEditable,
              !tv.isHiddenOrHasHiddenAncestor else {
            return
        }
        if window.firstResponder === tv { return }
        if let activeText = window.firstResponder as? NSTextView {
            if activeText.isEditable || activeText.selectedRange().length > 0 {
                return
            }
        }
        if window.firstResponder is NSTextField {
            return
        }
        if !allowOverridingList && Self.isInsideListControl(window.firstResponder) {
            return
        }
        window.makeFirstResponder(tv)
    }
}

/// Commercial-grade AppKit `NSTextView` composer for macOS built on an explicit TextKit 1 stack
/// with bulletproof CJK IME (`hasMarkedText()` + `hadMarkedTextAtKeyDown` + `isInsideInsertText`
/// + `doCommand(by:)`), width-responsive auto-growing height, visual-line prompt history,
/// slash-menu navigation, Return/Shift+Return/Option+Return, and Esc/Ctrl+C turn interruption.
struct AgentMacTextEditor: NSViewRepresentable {
    static let singleLineHeight: CGFloat = AgentComposerMetrics.singleLineHeight
    static let baseEditorHeight: CGFloat = AgentComposerMetrics.baseEditorHeight
    static let maxEditorHeight: CGFloat = AgentComposerMetrics.maxEditorHeight

    @Binding var text: String
    let inlineTokens: [UUID: AgentComposerItem]
    let inlineTokensRevision: Int
    let placeholder: String
    let isDisabled: Bool
    let isDark: Bool
    let menuActive: Bool
    let canSteer: Bool
    let focusRequestNonce: Int
    var focusHandle: AgentMacComposerFocusHandle? = nil
    let onFocusChange: (Bool) -> Void
    let onComposingChange: (Bool) -> Void
    let onUserEdit: () -> Void
    let onSubmit: (_ steer: Bool) -> Void
    let onEscape: () -> Void
    let onCtrlC: () -> Void
    let onMenuMove: (_ delta: Int) -> Void
    let onMenuTabComplete: () -> Void
    let onHistoryStep: (_ delta: Int) -> Bool
    var onPasteOverride: () -> Bool = { false }
    var onPasteFileOrImage: () -> Void = {}
    var onDropPasteboard: (NSPasteboard) -> Bool = { _ in false }
    var onHoverToken: (_ tokenId: UUID?, _ anchorX: CGFloat) -> Void = { _, _ in }
    var onClickToken: (_ tokenId: UUID) -> Void = { _ in }
    @Binding var dynamicHeight: CGFloat

    static func makeParagraphStyle() -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.minimumLineHeight = singleLineHeight
        p.maximumLineHeight = singleLineHeight
        return p
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        // Force overlay scrollers so legacy/mouse scrollbars NEVER steal 15pt of width from
        // `textView` and trigger an infinite width<->height layout oscillation loop!
        scrollView.scrollerStyle = .overlay
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true

        // Explicit TextKit 1 stack avoids macOS 12+ TextKit 2 -> TextKit 1 mid-flight fallback
        // and guarantees unbounded vertical growth for multi-line pastes & Shift+Return.
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        layoutManager.allowsNonContiguousLayout = true
        let textContainer = NSTextContainer(size: NSSize(width: 320, height: CGFloat.greatestFiniteMagnitude))
        textContainer.widthTracksTextView = true
        textContainer.lineFragmentPadding = 2
        layoutManager.addTextContainer(textContainer)
        storage.addLayoutManager(layoutManager)

        let textView = TUIInputTextView(
            frame: NSRect(x: 0, y: 0, width: 320, height: Self.baseEditorHeight),
            textContainer: textContainer
        )
        textView.delegate = context.coordinator
        textView.coordinator = context.coordinator
        textView.drawsBackground = false
        textView.isRichText = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.allowsUndo = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.minSize = NSSize(width: 0, height: Self.baseEditorHeight)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.autoresizingMask = [.width]
        textView.textContainerInset = NSSize(width: 0, height: 2)
        textView.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        textView.defaultParagraphStyle = Self.makeParagraphStyle()
        textView.isSelectable = true
        textView.isEditable = !isDisabled
        textView.registerForAgentDrops()
        textView.applyTheme(isDark: isDark)
        textView.applySerializedDraft(text, tokens: inlineTokens, isDark: isDark)
        textView.placeholderString = placeholder

        scrollView.documentView = textView
        context.coordinator.textView = textView
        focusHandle?.textView = textView
        context.coordinator.lastSyncedText = text
        context.coordinator.lastTokensRevision = inlineTokensRevision
        context.coordinator.lastFocusNonce = focusRequestNonce
        context.coordinator.scheduleRecalculateHeight()
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coord = context.coordinator
        coord.parent = self
        guard let textView = scrollView.documentView as? TUIInputTextView else { return }
        focusHandle?.textView = textView

        if textView.isEditable != !isDisabled {
            textView.isEditable = !isDisabled
        }
        textView.placeholderString = placeholder
        textView.applyTheme(isDark: isDark)

        // Distinguish genuine external mutations (Send clear, editQueuedPrompt, @file replace,
        // inline unpack) from echoes of editor typing so active CJK IME is never disrupted!
        if text != coord.lastSyncedText {
            coord.isApplyingParentUpdate = true
            defer { coord.isApplyingParentUpdate = false }
            if textView.hasMarkedText() {
                textView.inputContext?.discardMarkedText()
                textView.unmarkText()
                coord.reportComposing(false)
            }
            textView.applySerializedDraft(text, tokens: inlineTokens, isDark: isDark)
            coord.lastSyncedText = text
            coord.lastTokensRevision = inlineTokensRevision
            let end = textView.textStorage?.length ?? 0
            textView.setSelectedRange(NSRange(location: end, length: 0))
            textView.scrollRangeToVisible(NSRange(location: end, length: 0))
            textView.needsDisplay = true
            coord.scheduleRecalculateHeight()
        } else if inlineTokensRevision != coord.lastTokensRevision {
            // Refresh live inline pill thumbnails / upload status in-place without disturbing caret or IME!
            coord.lastTokensRevision = inlineTokensRevision
            textView.refreshInlineTokens(inlineTokens, isDark: isDark)
            coord.scheduleRecalculateHeight()
        }

        if focusRequestNonce != coord.lastFocusNonce {
            coord.lastFocusNonce = focusRequestNonce
            DispatchQueue.main.async { [weak textView] in
                guard let textView,
                      let window = textView.window,
                      window.isKeyWindow,
                      window.attachedSheet == nil,
                      NSApp.modalWindow == nil,
                      textView.isEditable,
                      !textView.isHiddenOrHasHiddenAncestor else { return }
                if window.firstResponder !== textView {
                    window.makeFirstResponder(textView)
                }
            }
        }
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: AgentMacTextEditor
        weak var textView: TUIInputTextView?
        var lastSyncedText: String = ""
        var lastTokensRevision: Int = 0
        var lastFocusNonce: Int = 0
        var isApplyingParentUpdate: Bool = false
        private var lastReportedFocus: Bool = false
        private var lastReportedComposing: Bool = false
        private var heightScheduled: Bool = false

        init(parent: AgentMacTextEditor) {
            self.parent = parent
        }

        func reportFocus(_ focused: Bool) {
            guard focused != lastReportedFocus else { return }
            lastReportedFocus = focused
            DispatchQueue.main.async { [weak self] in
                self?.parent.onFocusChange(focused)
            }
        }

        func reportComposing(_ composing: Bool) {
            guard composing != lastReportedComposing else { return }
            lastReportedComposing = composing
            DispatchQueue.main.async { [weak self] in
                self?.parent.onComposingChange(composing)
            }
        }

        func textDidBeginEditing(_ notification: Notification) {
            reportFocus(true)
        }

        func textDidEndEditing(_ notification: Notification) {
            reportFocus(false)
        }

        func textDidChange(_ notification: Notification) {
            guard !isApplyingParentUpdate, let tv = textView else { return }
            tv.reconcileHoveredTokenAfterEdit()
            let composing = tv.hasMarkedText()
            reportComposing(composing)
            if !composing {
                let current = tv.serializeDraftString()
                if lastSyncedText != current {
                    lastSyncedText = current
                    parent.text = current
                    parent.onUserEdit()
                }
            }
            tv.needsDisplay = true
            scheduleRecalculateHeight()
        }

        func scheduleRecalculateHeight() {
            guard !heightScheduled else { return }
            heightScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.heightScheduled = false
                self.recalculateHeightNow()
            }
        }

        func recalculateHeightNow() {
            guard let tv = textView,
                  let container = tv.textContainer,
                  let manager = tv.layoutManager,
                  tv.bounds.width > 10 else {
                return
            }
            // Empty composer with no active IME composition stays locked at exact `baseEditorHeight`
            // so placeholder <-> Latin <-> CJK IME <-> inline tokens never jump by even 1px.
            if (tv.textStorage?.length ?? 0) == 0 && !tv.hasMarkedText() {
                if abs(parent.dynamicHeight - AgentMacTextEditor.baseEditorHeight) > 0.5 {
                    parent.dynamicHeight = AgentMacTextEditor.baseEditorHeight
                }
                return
            }
            // Huge pastes immediately clamp to max composer height in O(1) without forcing
            // synchronous TextKit layout over tens of thousands of characters on MainActor.
            if tv.string.utf16.count > 16_000 {
                if abs(parent.dynamicHeight - AgentMacTextEditor.maxEditorHeight) > 0.5 {
                    parent.dynamicHeight = AgentMacTextEditor.maxEditorHeight
                }
                return
            }
            manager.ensureLayout(for: container)
            let used = manager.usedRect(for: container)
            let extraMaxY = manager.extraLineFragmentRect.isEmpty ? 0 : manager.extraLineFragmentRect.maxY
            let contentHeight = max(used.height, extraMaxY)
            let inset = tv.textContainerInset.height * 2
            let clamped = min(
                max(ceil(contentHeight + inset), AgentMacTextEditor.baseEditorHeight),
                AgentMacTextEditor.maxEditorHeight
            )
            if abs(parent.dynamicHeight - clamped) > 0.5 {
                parent.dynamicHeight = clamped
            }
        }
    }
}

/// Custom `NSTextView` subclass built for bulletproof macOS CJK IME (Pinyin, Wubi, WeType,
/// Sogou, Japanese, Korean 2-Set):
/// - Never intercepts keys while `hasMarkedText()` is true.
/// - Tracks `hadMarkedTextAtKeyDown` across `super.keyDown(with:)` so IMEs that commit and
///   forward `insertNewline:` / `cancelOperation:` in the same keystroke neither submit nor
///   inject phantom `\n` nor bubble Escape into `.onExitCommand`!
final class TUIInputTextView: NSTextView {
    weak var coordinator: AgentMacTextEditor.Coordinator?

    var placeholderString: String = "" {
        didSet {
            if placeholderString != oldValue {
                needsDisplay = true
            }
        }
    }

    private var appliedIsDark: Bool? = nil
    private var lastMeasuredWidth: CGFloat = 0
    private var placeholderColor: NSColor = NSColor(srgbRed: 0x76 / 255.0, green: 0x80 / 255.0, blue: 0x92 / 255.0, alpha: 1)
    private var hadMarkedTextAtKeyDown: Bool = false
    private var isInsideInsertText: Bool = false
    private let fixedMonoFont: NSFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    private var canonicalAttributes: [NSAttributedString.Key: Any] = [:]
    private var hoverTrackingArea: NSTrackingArea?
    private weak var hoveredAttachment: AgentInlineTokenAttachment?
    private var hoveredTokenId: UUID?

    private static let modifierMask: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
    private static let internalInlineDraftPasteboardType = NSPasteboard.PasteboardType("moe.lyn.nyaterminal.v2.agent-inline-draft")

    func applyTheme(isDark: Bool) {
        guard appliedIsDark != isDark else { return }
        appliedIsDark = isDark
        let resolvedTextColor: NSColor
        if isDark {
            resolvedTextColor = NSColor(srgbRed: 0xF3 / 255.0, green: 0xF5 / 255.0, blue: 0xF9 / 255.0, alpha: 1)
            textColor = resolvedTextColor
            insertionPointColor = NSColor(srgbRed: 0x7C / 255.0, green: 0xC4 / 255.0, blue: 0xFA / 255.0, alpha: 1)
            placeholderColor = NSColor(srgbRed: 0x76 / 255.0, green: 0x80 / 255.0, blue: 0x92 / 255.0, alpha: 1)
            selectedTextAttributes = [
                .backgroundColor: NSColor(srgbRed: 0x7C / 255.0, green: 0xC4 / 255.0, blue: 0xFA / 255.0, alpha: 0.28),
                .foregroundColor: resolvedTextColor,
            ]
        } else {
            resolvedTextColor = NSColor(srgbRed: 0x11 / 255.0, green: 0x13 / 255.0, blue: 0x17 / 255.0, alpha: 1)
            textColor = resolvedTextColor
            insertionPointColor = NSColor(srgbRed: 0x09 / 255.0, green: 0x69 / 255.0, blue: 0xDA / 255.0, alpha: 1)
            placeholderColor = NSColor(srgbRed: 0x6E / 255.0, green: 0x77 / 255.0, blue: 0x85 / 255.0, alpha: 1)
            selectedTextAttributes = [
                .backgroundColor: NSColor(srgbRed: 0x09 / 255.0, green: 0x69 / 255.0, blue: 0xDA / 255.0, alpha: 0.20),
                .foregroundColor: resolvedTextColor,
            ]
        }
        let para = AgentMacTextEditor.makeParagraphStyle()
        defaultParagraphStyle = para
        font = fixedMonoFont
        canonicalAttributes = [
            .font: fixedMonoFont,
            .foregroundColor: resolvedTextColor,
            .paragraphStyle: para,
            .baselineOffset: AgentComposerMetrics.baselineOffset,
        ]
        typingAttributes = canonicalAttributes
        normalizeParagraphMetrics()
        // Refresh existing inline pills immediately on Dark/Light theme switch!
        if let storage = textStorage, storage.length > 0 {
            let full = NSRange(location: 0, length: storage.length)
            storage.enumerateAttribute(.attachment, in: full, options: []) { value, range, _ in
                if let att = value as? AgentInlineTokenAttachment, att.isDark != isDark {
                    att.isDark = isDark
                    layoutManager?.invalidateDisplay(forCharacterRange: range)
                }
            }
        }
        needsDisplay = true
    }

    func normalizeParagraphMetrics() {
        guard !canonicalAttributes.isEmpty else { return }
        if !hasMarkedText() {
            typingAttributes = canonicalAttributes
        }
        guard let storage = textStorage, storage.length > 0 else { return }
        let full = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        // Apply canonical font/color/paragraphStyle/baselineOffset across BOTH text and attachment
        // runs (preserving `.attachment` itself) so caret placed after a pill NEVER loses font/color!
        storage.addAttributes(canonicalAttributes, range: full)
        storage.endEditing()
    }

    // MARK: - Inline NSTextAttachment Token Support (Claude Code Inline Pills)

    func serializeDraftString() -> String {
        guard let storage = textStorage, storage.length > 0 else { return "" }
        let nsStr = storage.string as NSString
        let full = NSRange(location: 0, length: storage.length)
        var out = ""
        out.reserveCapacity(storage.length)
        storage.enumerateAttribute(.attachment, in: full, options: []) { value, range, _ in
            if let tokenAtt = value as? AgentInlineTokenAttachment {
                out.append(AgentInlineDraftCodec.sentinel(for: tokenAtt.tokenId))
            } else {
                let sub = nsStr.substring(with: range).replacingOccurrences(of: "\u{FFFC}", with: "")
                out.append(sub)
            }
        }
        return out
    }

    func applySerializedDraft(_ raw: String, tokens: [UUID: AgentComposerItem], isDark: Bool) {
        guard let storage = textStorage else { return }
        clearHoveredToken()
        let parts = AgentInlineDraftCodec.parseParts(raw)
        let built = NSMutableAttributedString()
        for part in parts {
            switch part {
            case .text(let s):
                built.append(NSAttributedString(string: s, attributes: canonicalAttributes))
            case .token(let id):
                if let item = tokens[id] {
                    let att = AgentInlineTokenAttachment(item: item, isDark: isDark)
                    let attStr = NSMutableAttributedString(attachment: att)
                    attStr.addAttributes(canonicalAttributes, range: NSRange(location: 0, length: attStr.length))
                    built.append(attStr)
                }
            }
        }
        storage.beginEditing()
        storage.setAttributedString(built)
        storage.endEditing()
        if !canonicalAttributes.isEmpty {
            typingAttributes = canonicalAttributes
        }
    }

    func refreshInlineTokens(_ tokens: [UUID: AgentComposerItem], isDark: Bool) {
        guard let storage = textStorage, storage.length > 0 else { return }
        let full = NSRange(location: 0, length: storage.length)
        var changedRanges: [NSRange] = []
        storage.enumerateAttribute(.attachment, in: full, options: []) { value, range, _ in
            guard let att = value as? AgentInlineTokenAttachment else { return }
            if let latest = tokens[att.tokenId] {
                if att.item != latest || att.isDark != isDark {
                    att.isDark = isDark
                    att.item = latest
                    changedRanges.append(range)
                }
            } else if att.isDark != isDark {
                att.isDark = isDark
                changedRanges.append(range)
            }
        }
        guard !changedRanges.isEmpty else { return }
        for r in changedRanges {
            layoutManager?.invalidateLayout(forCharacterRange: r, actualCharacterRange: nil)
            layoutManager?.invalidateDisplay(forCharacterRange: r)
        }
        needsDisplay = true
    }

    func insertInlineTokenAtCurrentSelection(_ item: AgentComposerItem) {
        guard isEditable, let storage = textStorage else { return }
        if hasMarkedText() {
            inputContext?.discardMarkedText()
            unmarkText()
        }
        let isDark = appliedIsDark ?? true
        let att = AgentInlineTokenAttachment(item: item, isDark: isDark)
        let insertAttr = NSMutableAttributedString()

        let sel = selectedRange()
        let safeLoc = min(max(0, sel.location), storage.length)
        let safeLen = min(sel.length, storage.length - safeLoc)
        let replaceRange = NSRange(location: safeLoc, length: safeLen)

        // Add leading space if immediately preceded by non-whitespace text.
        if safeLoc > 0 {
            let prevChar = (storage.string as NSString).character(at: safeLoc - 1)
            if prevChar != 0x20 && prevChar != 0x0A && prevChar != 0x09 {
                insertAttr.append(NSAttributedString(string: " ", attributes: canonicalAttributes))
            }
        }

        let pillStr = NSMutableAttributedString(attachment: att)
        pillStr.addAttributes(canonicalAttributes, range: NSRange(location: 0, length: pillStr.length))
        insertAttr.append(pillStr)

        // Avoid double space when next character is already whitespace.
        let afterIdx = safeLoc + safeLen
        let needsTrailingSpace: Bool = {
            guard afterIdx < storage.length else { return true }
            let nextChar = (storage.string as NSString).character(at: afterIdx)
            return nextChar != 0x20 && nextChar != 0x0A && nextChar != 0x09
        }()
        if needsTrailingSpace {
            insertAttr.append(NSAttributedString(string: " ", attributes: canonicalAttributes))
        }

        guard shouldChangeText(in: replaceRange, replacementString: insertAttr.string) else { return }
        storage.beginEditing()
        storage.replaceCharacters(in: replaceRange, with: insertAttr)
        storage.endEditing()
        didChangeText()

        let newCaret = safeLoc + insertAttr.length
        setSelectedRange(NSRange(location: newCaret, length: 0))
        if !canonicalAttributes.isEmpty {
            typingAttributes = canonicalAttributes
        }
        syncCommittedTextToParent()
        needsDisplay = true
        coordinator?.scheduleRecalculateHeight()
    }

    // MARK: - Inline Token Hover Tracking & Click Handling

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    private func inlineTokenHit(at viewPoint: NSPoint) -> (tokenId: UUID, attachment: AgentInlineTokenAttachment, anchorX: CGFloat)? {
        guard let storage = textStorage,
              storage.length > 0,
              let lm = layoutManager,
              let tc = textContainer else {
            return nil
        }
        let tcPoint = NSPoint(x: viewPoint.x - textContainerOrigin.x, y: viewPoint.y - textContainerOrigin.y)
        guard tcPoint.x >= 0, tcPoint.y >= 0 else { return nil }
        var frac: CGFloat = 0
        let gIdx = lm.glyphIndex(for: tcPoint, in: tc, fractionOfDistanceThroughGlyph: &frac)
        guard gIdx < lm.numberOfGlyphs else { return nil }
        let charIdx = lm.characterIndexForGlyph(at: gIdx)
        guard charIdx < storage.length else { return nil }
        guard let att = storage.attribute(.attachment, at: charIdx, effectiveRange: nil) as? AgentInlineTokenAttachment else {
            return nil
        }
        let glyphRect = lm.boundingRect(forGlyphRange: NSRange(location: gIdx, length: 1), in: tc)
        guard glyphRect.insetBy(dx: -2, dy: -2).contains(tcPoint) else { return nil }
        return (att.tokenId, att, glyphRect.midX + textContainerOrigin.x)
    }

    func reconcileHoveredTokenAfterEdit() {
        guard let hovered = hoveredTokenId else { return }
        let current = serializeDraftString()
        if !current.contains(AgentInlineDraftCodec.sentinel(for: hovered)) {
            clearHoveredToken()
        }
    }

    private func clearHoveredToken(restoreIBeamIfInside: Bool = false) {
        if let old = hoveredAttachment {
            old.isHovered = false
            hoveredAttachment = nil
            needsDisplay = true
        }
        if hoveredTokenId != nil {
            hoveredTokenId = nil
            coordinator?.parent.onHoverToken(nil, 0)
            if restoreIBeamIfInside {
                NSCursor.iBeam.set()
            }
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if let hit = inlineTokenHit(at: pt) {
            NSCursor.pointingHand.set()
            if hoveredTokenId != hit.tokenId {
                hoveredAttachment?.isHovered = false
                hit.attachment.isHovered = true
                hoveredAttachment = hit.attachment
                hoveredTokenId = hit.tokenId
                needsDisplay = true
                coordinator?.parent.onHoverToken(hit.tokenId, hit.anchorX)
            }
        } else {
            clearHoveredToken(restoreIBeamIfInside: bounds.contains(pt))
            super.mouseMoved(with: event)
        }
    }

    override func mouseExited(with event: NSEvent) {
        clearHoveredToken()
        super.mouseExited(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        clearHoveredToken()
        super.scrollWheel(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 1 {
            let pt = convert(event.locationInWindow, from: nil)
            if let hit = inlineTokenHit(at: pt) {
                window?.makeFirstResponder(self)
                clearHoveredToken()
                coordinator?.parent.onClickToken(hit.tokenId)
                return
            }
        }
        super.mouseDown(with: event)
    }

    // MARK: - Copy / Cut / Paste Preservation of Inline Tokens (Zero Orphan `\u{FFFC}`)

    private func serializeRangeForClipboard(_ range: NSRange) -> (readable: String, internalDraft: String, hasToken: Bool) {
        guard let storage = textStorage, range.length > 0, NSMaxRange(range) <= storage.length else {
            return ("", "", false)
        }
        let nsStr = storage.string as NSString
        var readable = ""
        var internalDraft = ""
        var hasToken = false
        storage.enumerateAttribute(.attachment, in: range, options: []) { value, subRange, _ in
            if let tokenAtt = value as? AgentInlineTokenAttachment {
                hasToken = true
                readable.append(tokenAtt.item.promptInlineMarker)
                internalDraft.append(AgentInlineDraftCodec.sentinel(for: tokenAtt.tokenId))
            } else {
                let plain = nsStr.substring(with: subRange).replacingOccurrences(of: "\u{FFFC}", with: "")
                readable.append(plain)
                internalDraft.append(plain)
            }
        }
        return (readable, internalDraft, hasToken)
    }

    override func copy(_ sender: Any?) {
        let sel = selectedRange()
        guard sel.length > 0 else { return }
        let serialized = serializeRangeForClipboard(sel)
        let pb = NSPasteboard.general
        pb.clearContents()
        var types: [NSPasteboard.PasteboardType] = [.string]
        if serialized.hasToken {
            types.append(Self.internalInlineDraftPasteboardType)
        }
        pb.declareTypes(types, owner: nil)
        pb.setString(serialized.readable, forType: .string)
        if serialized.hasToken {
            pb.setString(serialized.internalDraft, forType: Self.internalInlineDraftPasteboardType)
        }
    }

    override func cut(_ sender: Any?) {
        guard isEditable else { return }
        let sel = selectedRange()
        guard sel.length > 0 else { return }
        copy(sender)
        if shouldChangeText(in: sel, replacementString: "") {
            textStorage?.deleteCharacters(in: sel)
            didChangeText()
            syncCommittedTextToParent()
            coordinator?.scheduleRecalculateHeight()
        }
    }

    private func stripOrphanObjectReplacements() {
        guard let storage = textStorage, storage.length > 0 else { return }
        let nsStr = storage.string as NSString
        var orphanRanges: [NSRange] = []
        let full = NSRange(location: 0, length: storage.length)
        storage.enumerateAttribute(.attachment, in: full, options: []) { value, range, _ in
            guard value == nil else { return }
            let sub = nsStr.substring(with: range)
            if sub.contains("\u{FFFC}") {
                var offset = 0
                for u in sub.utf16 {
                    if u == 0xFFFC {
                        orphanRanges.append(NSRange(location: range.location + offset, length: 1))
                    }
                    offset += 1
                }
            }
        }
        guard !orphanRanges.isEmpty else { return }
        storage.beginEditing()
        for r in orphanRanges.reversed() {
            storage.deleteCharacters(in: r)
        }
        storage.endEditing()
    }

    private func tryPasteInternalInlineDraft() -> Bool {
        guard let internalDraft = NSPasteboard.general.string(forType: Self.internalInlineDraftPasteboardType),
              AgentInlineDraftCodec.containsAnySentinel(internalDraft),
              let coord = coordinator,
              let storage = textStorage else {
            return false
        }
        let tokens = coord.parent.inlineTokens
        let isDark = appliedIsDark ?? true
        let parts = AgentInlineDraftCodec.parseParts(internalDraft)
        let built = NSMutableAttributedString()
        for part in parts {
            switch part {
            case .text(let s):
                built.append(NSAttributedString(string: s, attributes: canonicalAttributes))
            case .token(let id):
                if let item = tokens[id] {
                    let att = AgentInlineTokenAttachment(item: item, isDark: isDark)
                    let attStr = NSMutableAttributedString(attachment: att)
                    attStr.addAttributes(canonicalAttributes, range: NSRange(location: 0, length: attStr.length))
                    built.append(attStr)
                }
            }
        }
        let sel = selectedRange()
        guard shouldChangeText(in: sel, replacementString: built.string) else { return true }
        storage.beginEditing()
        storage.replaceCharacters(in: sel, with: built)
        storage.endEditing()
        didChangeText()
        setSelectedRange(NSRange(location: sel.location + built.length, length: 0))
        if !canonicalAttributes.isEmpty { typingAttributes = canonicalAttributes }
        syncCommittedTextToParent()
        coordinator?.scheduleRecalculateHeight()
        return true
    }

    func registerForAgentDrops() {
        registerForDraggedTypes(FileClipboardService.supportedDragTypes + [.string])
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard isEditable else { return [] }
        let pb = sender.draggingPasteboard
        if pb.types?.contains(NyaPasteboardType.fileRefs) == true
            || pb.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
            || pb.canReadObject(forClasses: [NSImage.self, NSFilePromiseReceiver.self], options: nil) {
            return .copy
        }
        return super.draggingEntered(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard isEditable else { return false }
        if coordinator?.parent.onDropPasteboard(sender.draggingPasteboard) == true {
            return true
        }
        let handled = super.performDragOperation(sender)
        if handled {
            stripOrphanObjectReplacements()
            normalizeParagraphMetrics()
            syncCommittedTextToParent()
            coordinator?.scheduleRecalculateHeight()
        }
        return handled
    }

    override func paste(_ sender: Any?) {
        guard isEditable else { return }
        if tryPasteInternalInlineDraft() {
            return
        }
        if coordinator?.parent.onPasteOverride() == true {
            return
        }
        pasteAsPlainText(sender)
    }

    override func pasteAsPlainText(_ sender: Any?) {
        guard isEditable else { return }
        super.pasteAsPlainText(sender)
        stripOrphanObjectReplacements()
        normalizeParagraphMetrics()
        syncCommittedTextToParent()
        coordinator?.scheduleRecalculateHeight()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, isEditable, window.isKeyWindow, window.attachedSheet == nil, NSApp.modalWindow == nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  let win = self.window,
                  win.isKeyWindow,
                  win.attachedSheet == nil,
                  NSApp.modalWindow == nil,
                  self.isEditable,
                  !self.isHiddenOrHasHiddenAncestor else { return }
            if let existing = win.firstResponder as? NSTextView,
               existing.isEditable || existing.selectedRange().length > 0 {
                return
            }
            if win.firstResponder is NSTextField { return }
            win.makeFirstResponder(self)
        }
    }

    override func layout() {
        super.layout()
        if abs(bounds.width - lastMeasuredWidth) > 0.5 {
            lastMeasuredWidth = bounds.width
            coordinator?.scheduleRecalculateHeight()
        }
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { coordinator?.reportFocus(true) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { coordinator?.reportFocus(false) }
        return ok
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if (textStorage?.length ?? 0) == 0 && !hasMarkedText() && !placeholderString.isEmpty {
            let para = NSMutableParagraphStyle()
            para.lineBreakMode = .byTruncatingTail
            para.minimumLineHeight = AgentMacTextEditor.singleLineHeight
            para.maximumLineHeight = AgentMacTextEditor.singleLineHeight
            let attrs: [NSAttributedString.Key: Any] = [
                .font: fixedMonoFont,
                .foregroundColor: placeholderColor,
                .paragraphStyle: para,
                .baselineOffset: AgentComposerMetrics.baselineOffset,
            ]
            let x = textContainerInset.width + (textContainer?.lineFragmentPadding ?? 2)
            let y = textContainerInset.height
            let rect = NSRect(x: x, y: y, width: max(0, bounds.width - x * 2), height: max(AgentMacTextEditor.singleLineHeight, bounds.height - y))
            (placeholderString as NSString).draw(in: rect, withAttributes: attrs)
        }
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting stillSelectingFlag: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelectingFlag)
        if !hasMarkedText() && !canonicalAttributes.isEmpty {
            typingAttributes = canonicalAttributes
        }
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if !canonicalAttributes.isEmpty {
            typingAttributes = canonicalAttributes
        }
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        coordinator?.reportComposing(hasMarkedText())
        needsDisplay = true
        coordinator?.scheduleRecalculateHeight()
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        if !canonicalAttributes.isEmpty {
            typingAttributes = canonicalAttributes
        }
        isInsideInsertText = true
        super.insertText(string, replacementRange: replacementRange)
        isInsideInsertText = false
        if !hasMarkedText() && !canonicalAttributes.isEmpty {
            typingAttributes = canonicalAttributes
        }
        syncCommittedTextToParent()
        coordinator?.reportComposing(hasMarkedText())
        needsDisplay = true
        coordinator?.scheduleRecalculateHeight()
    }

    override func unmarkText() {
        super.unmarkText()
        guard coordinator?.isApplyingParentUpdate != true else { return }
        coordinator?.reportComposing(hasMarkedText())
        if !isInsideInsertText {
            syncCommittedTextToParent()
        }
        needsDisplay = true
        coordinator?.scheduleRecalculateHeight()
    }

    override func keyDown(with event: NSEvent) {
        let wasComposing = hasMarkedText()
        hadMarkedTextAtKeyDown = wasComposing
        defer { hadMarkedTextAtKeyDown = false }

        // 1. NEVER hijack keys while CJK IME is composing marked text.
        if wasComposing {
            super.keyDown(with: event)
            return
        }

        let mods = event.modifierFlags.intersection(Self.modifierMask)

        // 2. Ctrl+C with empty selection interrupts the running turn (authentic TUI habit).
        if mods == .control,
           event.charactersIgnoringModifiers?.lowercased() == "c",
           selectedRange().length == 0 {
            coordinator?.parent.onCtrlC()
            return
        }

        // 2b. Shift+Cmd+V explicitly pastes clipboard files or images even when plain text is present.
        if mods == [.command, .shift],
           event.charactersIgnoringModifiers?.lowercased() == "v" {
            coordinator?.parent.onPasteFileOrImage()
            return
        }

        // 3. Cmd+Return submits cleanly (handles both main Return 36 and Numpad Enter 76).
        if (event.keyCode == 36 || event.keyCode == 76) && mods == .command {
            syncCommittedTextToParent()
            coordinator?.parent.onSubmit(false)
            return
        }

        // 4. Option+Return steers active turn if supported; otherwise inserts newline.
        if (event.keyCode == 36 || event.keyCode == 76) && mods == .option {
            if coordinator?.parent.canSteer == true {
                syncCommittedTextToParent()
                coordinator?.parent.onSubmit(true)
                return
            }
            super.insertNewline(nil)
            return
        }

        super.keyDown(with: event)
    }

    override func doCommand(by selector: Selector) {
        // Case A: Escape during or immediately ending IME composition MUST be swallowed
        // cleanly so it NEVER bubbles up the responder chain to `.onExitCommand`!
        if selector == #selector(cancelOperation(_:)) && (hasMarkedText() || hadMarkedTextAtKeyDown) {
            return
        }

        // Case B: Commit-then-forward IMEs (Korean 2-Set, WeType/Sogou) commit marked text
        // during `keyDown` and then invoke `insertNewline:` / `insertTab:` / arrow / backspace commands.
        // Swallow cleanly so Return/Backspace never injects bogus `\n`, submits, or deletes staged chips!
        if hadMarkedTextAtKeyDown && !hasMarkedText() {
            switch selector {
            case #selector(insertNewline(_:)),
                 #selector(insertNewlineIgnoringFieldEditor(_:)),
                 #selector(insertLineBreak(_:)),
                 #selector(insertTab(_:)),
                 #selector(deleteBackward(_:)),
                 #selector(moveUp(_:)),
                 #selector(moveDown(_:)):
                syncCommittedTextToParent()
                return
            default:
                break
            }
        }

        if hasMarkedText() {
            super.doCommand(by: selector)
            return
        }

        let mods = NSApp.currentEvent?.modifierFlags.intersection(Self.modifierMask) ?? []

        switch selector {
        case #selector(insertNewline(_:)):
            if mods.contains(.shift) {
                super.insertNewline(nil)
                return
            }
            syncCommittedTextToParent()
            coordinator?.parent.onSubmit(false)
            return

        case #selector(cancelOperation(_:)):
            coordinator?.parent.onEscape()
            return

        case #selector(insertTab(_:)):
            if coordinator?.parent.menuActive == true {
                coordinator?.parent.onMenuTabComplete()
                return
            }
            super.doCommand(by: selector)
            return

        case #selector(moveUp(_:)):
            if coordinator?.parent.menuActive == true {
                coordinator?.parent.onMenuMove(-1)
                return
            }
            if isCursorOnFirstVisualLine, coordinator?.parent.onHistoryStep(-1) == true {
                return
            }
            super.doCommand(by: selector)
            return

        case #selector(moveDown(_:)):
            if coordinator?.parent.menuActive == true {
                coordinator?.parent.onMenuMove(1)
                return
            }
            if isCursorOnLastVisualLine, coordinator?.parent.onHistoryStep(1) == true {
                return
            }
            super.doCommand(by: selector)
            return

        default:
            super.doCommand(by: selector)
        }
    }

    private func syncCommittedTextToParent() {
        guard !hasMarkedText(),
              let coord = coordinator,
              !coord.isApplyingParentUpdate else { return }
        let current = serializeDraftString()
        if coord.lastSyncedText != current {
            coord.lastSyncedText = current
            coord.parent.text = current
            coord.parent.onUserEdit()
        }
    }

    private var isCursorOnFirstVisualLine: Bool {
        guard let lm = layoutManager, let tc = textContainer else { return true }
        lm.ensureLayout(for: tc)
        let totalGlyphs = lm.numberOfGlyphs
        if totalGlyphs == 0 { return true }
        let firstRect = lm.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil)
        let charLoc = min(selectedRange().location, string.utf16.count)
        if charLoc == string.utf16.count && !lm.extraLineFragmentRect.isEmpty {
            return abs(lm.extraLineFragmentRect.minY - firstRect.minY) < 1.0
        }
        let glyphIdx = min(lm.glyphIndexForCharacter(at: min(charLoc, max(0, string.utf16.count - 1))), totalGlyphs - 1)
        let cursorRect = lm.lineFragmentRect(forGlyphAt: glyphIdx, effectiveRange: nil)
        return abs(cursorRect.minY - firstRect.minY) < 1.0
    }

    private var isCursorOnLastVisualLine: Bool {
        guard let lm = layoutManager, let tc = textContainer else { return true }
        lm.ensureLayout(for: tc)
        let totalGlyphs = lm.numberOfGlyphs
        if totalGlyphs == 0 { return true }
        let charLoc = min(selectedRange().location, string.utf16.count)
        if charLoc >= string.utf16.count { return true }
        let glyphIdx = min(lm.glyphIndexForCharacter(at: charLoc), totalGlyphs - 1)
        let cursorRect = lm.lineFragmentRect(forGlyphAt: glyphIdx, effectiveRange: nil)
        let lastRect = lm.lineFragmentRect(forGlyphAt: totalGlyphs - 1, effectiveRange: nil)
        return abs(cursorRect.minY - lastRect.minY) < 1.0
    }
}

// MARK: - Unified Claude-Code-Style Surface Focus Bridge (Click-Anywhere & Type-Anywhere)

/// Installs scoped local mouse & keyboard monitors bounded strictly to the `NyaAgentSurface`
/// viewport frame so the agent canvas feels like one unified terminal surface:
/// - Single click anywhere inside the viewport focuses the composer (while preserving drag-to-select,
///   double/triple-click word/line selection, file link previews, menus, and tray inputs).
/// - Typing any printable character (including CJK IME first keystroke!) while timeline text or
///   the viewport background holds focus seamlessly focuses the composer and delivers that keystroke.
struct AgentMacSurfaceFocusBridge: NSViewRepresentable {
    let focusHandle: AgentMacComposerFocusHandle
    let hasPendingInteractions: () -> Bool
    let canInterrupt: () -> Bool
    let onCtrlC: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            focusHandle: focusHandle,
            hasPendingInteractions: hasPendingInteractions,
            canInterrupt: canInterrupt,
            onCtrlC: onCtrlC
        )
    }

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView()
        context.coordinator.attach(to: view)
        return view
    }

    func updateNSView(_ nsView: AnchorView, context: Context) {
        context.coordinator.focusHandle = focusHandle
        context.coordinator.hasPendingInteractions = hasPendingInteractions
        context.coordinator.canInterrupt = canInterrupt
        context.coordinator.onCtrlC = onCtrlC
        context.coordinator.attach(to: nsView)
    }

    static func dismantleNSView(_ nsView: AnchorView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class AnchorView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    @MainActor
    final class Coordinator {
        var focusHandle: AgentMacComposerFocusHandle
        var hasPendingInteractions: () -> Bool
        var canInterrupt: () -> Bool
        var onCtrlC: () -> Void

        private final class MonitorTokens: @unchecked Sendable {
            private let lock = OSAllocatedUnfairLock<(mouse: Any?, key: Any?)>(initialState: (nil, nil))

            var isInstalled: Bool {
                lock.withLock { $0.mouse != nil || $0.key != nil }
            }

            func set(mouse: Any?, key: Any?) {
                lock.withLock { $0 = (mouse, key) }
            }

            func takeAll() -> (mouse: Any?, key: Any?) {
                lock.withLock { state in
                    let prev = state
                    state = (nil, nil)
                    return prev
                }
            }
        }

        private weak var anchorView: AnchorView?
        private let monitors = MonitorTokens()
        private var mouseDownPoint: NSPoint?
        private var mouseDownInsideSurface: Bool = false
        private var pendingFocusWorkItem: DispatchWorkItem?

        init(
            focusHandle: AgentMacComposerFocusHandle,
            hasPendingInteractions: @escaping () -> Bool,
            canInterrupt: @escaping () -> Bool,
            onCtrlC: @escaping () -> Void
        ) {
            self.focusHandle = focusHandle
            self.hasPendingInteractions = hasPendingInteractions
            self.canInterrupt = canInterrupt
            self.onCtrlC = onCtrlC
        }

        deinit {
            let tokens = monitors.takeAll()
            if tokens.mouse != nil || tokens.key != nil {
                DispatchQueue.main.async {
                    if let mm = tokens.mouse { NSEvent.removeMonitor(mm) }
                    if let km = tokens.key { NSEvent.removeMonitor(km) }
                }
            }
        }

        func attach(to view: AnchorView) {
            anchorView = view
            guard !monitors.isInstalled else { return }

            let mm = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
                self?.handleMouseEvent(event)
                return event
            }
            let km = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                return self.handleKeyDown(event)
            }
            monitors.set(mouse: mm, key: km)
        }

        func detach() {
            pendingFocusWorkItem?.cancel()
            pendingFocusWorkItem = nil
            let tokens = monitors.takeAll()
            if let mm = tokens.mouse { NSEvent.removeMonitor(mm) }
            if let km = tokens.key { NSEvent.removeMonitor(km) }
            anchorView = nil
        }

        private func cancelPendingFocus() {
            pendingFocusWorkItem?.cancel()
            pendingFocusWorkItem = nil
        }

        private func isPointInsideSurface(_ windowPoint: NSPoint) -> Bool {
            guard let anchor = anchorView,
                  anchor.window != nil,
                  !anchor.isHiddenOrHasHiddenAncestor,
                  !anchor.bounds.isEmpty else { return false }
            let local = anchor.convert(windowPoint, from: nil)
            return anchor.bounds.contains(local)
        }

        private func isResponderScopedToSurface(_ responder: NSResponder?, in window: NSWindow) -> Bool {
            guard let anchor = anchorView,
                  anchor.window === window,
                  !anchor.isHiddenOrHasHiddenAncestor,
                  !anchor.bounds.isEmpty else { return false }
            guard let responder else { return true }
            if responder === window || responder === window.contentView || responder === anchor {
                return true
            }
            if let view = responder as? NSView {
                guard view.window === window else { return false }
                // Never steal from Sidebar, Files table, or any subview inside them.
                if AgentMacComposerFocusHandle.isInsideListControl(view) { return false }
                // Reject ancestor/container views that wrap Sidebar + Surface + Files together.
                if anchor.isDescendant(of: view) { return false }
                let anchorRect = anchor.convert(anchor.bounds, to: nil).insetBy(dx: -2, dy: -2)
                let srcRect = view.visibleRect.isEmpty ? view.bounds : view.visibleRect
                let viewRect = view.convert(srcRect, to: nil)
                let center = NSPoint(x: viewRect.midX, y: viewRect.midY)
                return anchorRect.contains(center)
                    && viewRect.minX >= anchorRect.minX - 2
                    && viewRect.maxX <= anchorRect.maxX + 2
            }
            return false
        }

        private func inspectHitView(in window: NSWindow, windowPoint: NSPoint) -> (skip: Bool, isSelectableText: Bool) {
            guard let contentView = window.contentView else { return (false, false) }
            let hitPoint: NSPoint
            if let superview = contentView.superview {
                hitPoint = superview.convert(windowPoint, from: nil)
            } else {
                hitPoint = windowPoint
            }
            var cur = contentView.hitTest(hitPoint)
            var selectableText = false
            while let v = cur {
                if v is TUIInputTextView || v is NSPopUpButton || v is NSScroller || v is NSTextField {
                    return (true, false)
                }
                if let tv = v as? NSTextView {
                    if tv.isEditable {
                        return (true, false)
                    }
                    if tv.isSelectable {
                        selectableText = true
                    }
                }
                cur = v.superview
            }
            return (false, selectableText)
        }

        private func handleMouseEvent(_ event: NSEvent) {
            guard let anchor = anchorView,
                  let window = anchor.window,
                  event.window === window,
                  window.attachedSheet == nil,
                  NSApp.modalWindow == nil,
                  !anchor.isHiddenOrHasHiddenAncestor else {
                mouseDownInsideSurface = false
                mouseDownPoint = nil
                cancelPendingFocus()
                return
            }

            if event.type == .leftMouseDown {
                cancelPendingFocus()
                let inside = isPointInsideSurface(event.locationInWindow)
                mouseDownInsideSurface = inside
                mouseDownPoint = inside ? event.locationInWindow : nil
                return
            }

            guard event.type == .leftMouseUp,
                  mouseDownInsideSurface,
                  let start = mouseDownPoint else {
                mouseDownInsideSurface = false
                mouseDownPoint = nil
                return
            }
            mouseDownInsideSurface = false
            mouseDownPoint = nil

            // Preserve Shift+Click range extension, Control+Click context menus, and Command/Option clicks.
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            guard mods.isEmpty else { return }

            // Keep approval tray 1-3 shortcuts & tray interactions unobstructed while pending.
            if hasPendingInteractions() { return }

            // Preserve drag-to-select and double/triple-click word/line selection.
            guard event.clickCount == 1 else { return }
            let dist = hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y)
            guard dist < 4.5, isPointInsideSurface(event.locationInWindow) else { return }

            let hitInfo = inspectHitView(in: window, windowPoint: event.locationInWindow)
            if hitInfo.skip { return }

            // Clicking empty canvas focuses immediately on the next runloop turn.
            // Clicking selectable read-only timeline text defers briefly so double/triple-click
            // cancels it with zero focus bounce or compact-dock layout shift; typing cancels
            // the delay and focuses synchronously at 0ms via `handleKeyDown`.
            let work = DispatchWorkItem { [weak self] in
                guard let self,
                      let anchor = self.anchorView,
                      let win = anchor.window,
                      win.isKeyWindow,
                      win.attachedSheet == nil,
                      NSApp.modalWindow == nil,
                      !anchor.isHiddenOrHasHiddenAncestor,
                      !self.hasPendingInteractions(),
                      let composer = self.focusHandle.textView,
                      composer.window === win,
                      composer.isEditable,
                      !composer.isHiddenOrHasHiddenAncestor else {
                    return
                }
                if win.firstResponder === composer { return }
                if let activeTV = win.firstResponder as? NSTextView {
                    if activeTV.isEditable || activeTV.selectedRange().length > 0 {
                        return
                    }
                }
                if win.firstResponder is NSTextField {
                    return
                }
                win.makeFirstResponder(composer)
            }
            pendingFocusWorkItem = work
            if hitInfo.isSelectableText {
                let delay = min(NSEvent.doubleClickInterval, 0.22)
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            } else {
                DispatchQueue.main.async(execute: work)
            }
        }

        private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
            guard let anchor = anchorView,
                  let window = anchor.window,
                  event.window === window,
                  window.isKeyWindow,
                  window.attachedSheet == nil,
                  NSApp.modalWindow == nil,
                  !anchor.isHiddenOrHasHiddenAncestor,
                  !anchor.bounds.isEmpty,
                  let composer = focusHandle.textView,
                  composer.window === window,
                  composer.isEditable,
                  !composer.isHiddenOrHasHiddenAncestor else {
                return event
            }

            if window.firstResponder === composer {
                return event
            }
            if let activeTV = window.firstResponder as? NSTextView, activeTV.isEditable {
                return event
            }
            if window.firstResponder is NSTextField {
                return event
            }
            guard isResponderScopedToSurface(window.firstResponder, in: window) else {
                return event
            }

            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])

            // Ctrl+C with empty selection interrupts the active turn even when timeline has focus.
            if mods == .control,
               event.charactersIgnoringModifiers?.lowercased() == "c" {
                let hasSelection = (window.firstResponder as? NSTextView)?.selectedRange().length ?? 0 > 0
                if !hasSelection && canInterrupt() {
                    cancelPendingFocus()
                    onCtrlC()
                    return nil
                }
                return event
            }

            // Never hijack Command / Control / Option shortcuts (⌘C copy, ⌘K switcher, ⌘W close, etc.).
            if mods.contains(.command) || mods.contains(.control) || mods.contains(.option) {
                return event
            }

            // Keep navigation, Esc, Tab, Return, and function keys untouched.
            let excludedKeyCodes: Set<UInt16> = [
                36, 48, 53, 76, // Return, Tab, Esc, Numpad Enter
                115, 116, 117, 119, 121, // Home, PgUp, FwdDel, End, PgDn
                123, 124, 125, 126, // Arrows
            ]
            if excludedKeyCodes.contains(event.keyCode) {
                return event
            }

            // Allow Backspace to jump back to composer when composer already has draft text.
            if event.keyCode == 51 {
                if !composer.string.isEmpty {
                    cancelPendingFocus()
                    window.makeFirstResponder(composer)
                }
                return event
            }

            guard let chars = event.characters, !chars.isEmpty else {
                return event
            }

            // Keep 1..9 digit shortcuts working for pending approval trays when composer isn't focused.
            if hasPendingInteractions(),
               chars.count == 1,
               let ch = chars.first,
               ch >= "1" && ch <= "9" {
                return event
            }

            // Printable scalar -> focus composer synchronously so AppKit delivers this exact event
            // (including Chinese Pinyin / CJK IME composition!) straight into `TUIInputTextView`.
            let hasPrintable = chars.unicodeScalars.contains { scalar in
                scalar.value >= 0x20 && !(0xF700...0xF8FF).contains(scalar.value)
            }
            guard hasPrintable else { return event }

            // Avoid stealing Space when an AppKit control is explicitly focused.
            if event.keyCode == 49 && window.firstResponder is NSControl {
                return event
            }

            cancelPendingFocus()
            window.makeFirstResponder(composer)
            return event
        }
    }
}
#endif
