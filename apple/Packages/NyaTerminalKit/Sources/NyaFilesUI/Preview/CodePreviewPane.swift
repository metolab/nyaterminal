import SwiftUI

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// High-performance Code & Text Preview pane:
/// - macOS: Clean container holding a clipped sibling `CodeLineGutterView` (`NSView`) beside an explicit
///   TextKit 1 `NSScrollView` + `HighlightableCodeTextView` with non-contiguous viewport layout,
///   avoiding macOS 14+/26 unclipped `NSRulerView` rendering bugs and CoreText single-line hangs,
///   supporting native `⌘F` Find Bar, off-main-thread highlighting, and `file:line` jump highlights!
/// - iOS: Responsive syntax-highlighted scrollable code view with line numbers and text selection.
struct CodePreviewPane: View {
    let content: TextPreviewContent
    let isFormatted: Bool
    let fontSize: CGFloat
    let wordWrap: Bool
    let fontFamily: String?
    let findTriggerToken: UInt64
    let onLoadFull: () -> Void

    init(
        content: TextPreviewContent,
        isFormatted: Bool = false,
        fontSize: CGFloat,
        wordWrap: Bool,
        fontFamily: String?,
        findTriggerToken: UInt64 = 0,
        onLoadFull: @escaping () -> Void
    ) {
        self.content = content
        self.isFormatted = isFormatted
        self.fontSize = fontSize
        self.wordWrap = wordWrap
        self.fontFamily = fontFamily
        self.findTriggerToken = findTriggerToken
        self.onLoadFull = onLoadFull
    }

    @Environment(\.colorScheme) private var colorScheme

    private var displayedText: String {
        content.displayedText(formatted: isFormatted)
    }

    private var activeHighlightLine: Int? {
        isFormatted ? nil : content.highlightLine
    }

    var body: some View {
        VStack(spacing: 0) {
            if content.isTruncated {
                HStack(spacing: 8) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(
                        "Showing first \(FileMetadataFormatter.formatSize(UInt64(content.text.utf8.count), isDirectory: false)) of \(FileMetadataFormatter.formatSize(content.totalSize, isDirectory: false))"
                            + (isFormatted ? " · Formatted" : "")
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    Spacer()
                    Button("Load Full File") {
                        onLoadFull()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.12))
                Divider()
            }

            #if canImport(AppKit)
            MacCodeTextView(
                contentID: content.contentID,
                isFormatted: isFormatted,
                text: displayedText,
                fileExtension: content.fileExtension,
                highlightLine: activeHighlightLine,
                fontSize: fontSize,
                wordWrap: wordWrap,
                fontFamily: fontFamily,
                isDark: colorScheme == .dark
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            #else
            IOSCodeTextView(
                contentID: content.contentID,
                isFormatted: isFormatted,
                text: displayedText,
                fileExtension: content.fileExtension,
                highlightLine: activeHighlightLine,
                fontSize: fontSize,
                wordWrap: wordWrap,
                fontFamily: fontFamily,
                isDark: colorScheme == .dark,
                findTriggerToken: findTriggerToken
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            #endif
        }
    }
}

private struct LineScanMetrics {
    let lineStarts: [Int]
    let gutterWidth: CGFloat
    let lineCount: Int
    let maxLineUTF16: Int
    let widestLineRange: NSRange
    let longestUTF16LineRange: NSRange
    let hasTokenizableLine: Bool
}

private enum CodeLineScanner {
    /// Single-pass line scanner computing UTF-16 line starts, max UTF-16 line length, visually
    /// widest / longest UTF-16 line ranges, and whether any line falls within syntax-highlighting
    /// bounds — with zero Objective-C bridging calls on the common UTF-8 fast path.
    static func scan(
        _ text: String,
        gutterDigitWidth: CGFloat,
        gutterPadding: CGFloat
    ) -> LineScanMetrics {
        let ns = text as NSString
        let totalUTF16 = ns.length
        guard totalUTF16 > 0 else {
            let width = ceil(3 * gutterDigitWidth + gutterPadding)
            return LineScanMetrics(
                lineStarts: [0],
                gutterWidth: width,
                lineCount: 1,
                maxLineUTF16: 0,
                widestLineRange: NSRange(location: 0, length: 0),
                longestUTF16LineRange: NSRange(location: 0, length: 0),
                hasTokenizableLine: false
            )
        }

        // Fast pure-Swift UTF-8 pass -> exact UTF-16 offsets + visual column estimate.
        if let fast = scanUTF8(text, expectedUTF16Length: totalUTF16, gutterDigitWidth: gutterDigitWidth, gutterPadding: gutterPadding) {
            return fast
        }

        // Fallback for any unusual bridged NSString representation.
        var starts: [Int] = [0]
        var pos = 0
        var maxLineLen = 0
        var widestStart = 0
        var hasTokenizableLine = false

        while pos < totalUTF16 {
            let nl = ns.range(of: "\n", options: [], range: NSRange(location: pos, length: totalUTF16 - pos))
            let lineEnd = (nl.location == NSNotFound) ? totalUTF16 : nl.location
            let segLen = lineEnd - pos
            if pos < SyntaxHighlighter.maxTokenizeUTF16 && segLen > 0 && segLen <= SyntaxHighlighter.maxLineTokenizeUTF16 {
                hasTokenizableLine = true
            }
            if segLen > maxLineLen {
                maxLineLen = segLen
                widestStart = pos
            }
            if nl.location == NSNotFound { break }
            let next = nl.location + 1
            if next <= totalUTF16 {
                starts.append(next)
            }
            pos = next
        }

        let digits = max(3, String(starts.count).count)
        let longestRange = NSRange(location: widestStart, length: maxLineLen)
        return LineScanMetrics(
            lineStarts: starts,
            gutterWidth: ceil(CGFloat(digits) * gutterDigitWidth + gutterPadding),
            lineCount: starts.count,
            maxLineUTF16: maxLineLen,
            widestLineRange: longestRange,
            longestUTF16LineRange: longestRange,
            hasTokenizableLine: hasTokenizableLine
        )
    }

    private static func scanUTF8(
        _ text: String,
        expectedUTF16Length: Int,
        gutterDigitWidth: CGFloat,
        gutterPadding: CGFloat
    ) -> LineScanMetrics? {
        var starts: [Int] = [0]
        var u16Pos = 0
        var lineStartU16 = 0
        var lineCols = 0
        var maxLineU16 = 0
        var maxVisualCols = 0
        var widestRange = NSRange(location: 0, length: 0)
        var longestRange = NSRange(location: 0, length: 0)
        var hasTokenizableLine = false

        @inline(__always)
        func finishLine(endU16: Int) {
            let lineLen = endU16 - lineStartU16
            if lineStartU16 < SyntaxHighlighter.maxTokenizeUTF16
                && lineLen > 0
                && lineLen <= SyntaxHighlighter.maxLineTokenizeUTF16 {
                hasTokenizableLine = true
            }
            if lineLen > maxLineU16 {
                maxLineU16 = lineLen
                longestRange = NSRange(location: lineStartU16, length: lineLen)
            }
            if lineCols > maxVisualCols {
                maxVisualCols = lineCols
                widestRange = NSRange(location: lineStartU16, length: lineLen)
            }
        }

        let utf8 = text.utf8
        for byte in utf8 {
            if byte < 0x80 {
                if byte == 0x0A { // '\n'
                    finishLine(endU16: u16Pos)
                    u16Pos += 1
                    starts.append(u16Pos)
                    lineStartU16 = u16Pos
                    lineCols = 0
                } else if byte == 0x0D { // '\r'
                    u16Pos += 1
                } else {
                    u16Pos += 1
                    lineCols += (byte == 0x09) ? 4 : 1
                }
            } else if byte < 0xC0 {
                // UTF-8 continuation byte — does not start a new code unit.
                continue
            } else if byte < 0xE3 {
                // 2-byte UTF-8 and narrow 3-byte symbols (U+0080...U+2FFF, e.g. ─, →, —, •, “”)
                u16Pos += 1
                lineCols += 1
            } else if byte < 0xF0 {
                // 3-byte wide scripts (U+3000+, CJK / Hiragana / Katakana / Hangul / Fullwidth)
                u16Pos += 1
                lineCols += 2
            } else {
                // 4-byte UTF-8 (astral / emoji -> UTF-16 surrogate pair)
                u16Pos += 2
                lineCols += 2
            }
        }
        finishLine(endU16: u16Pos)

        guard u16Pos == expectedUTF16Length else { return nil }
        let digits = max(3, String(starts.count).count)
        return LineScanMetrics(
            lineStarts: starts,
            gutterWidth: ceil(CGFloat(digits) * gutterDigitWidth + gutterPadding),
            lineCount: starts.count,
            maxLineUTF16: maxLineU16,
            widestLineRange: widestRange,
            longestUTF16LineRange: longestRange,
            hasTokenizableLine: hasTokenizableLine
        )
    }
}

private enum CodePreviewThresholds {
    /// Documents smaller than this (and with normal line lengths) use exact full layout (<2 ms).
    static let fullLayoutMaxUTF16: Int = 48 * 1024
    static let fullLayoutMaxLineUTF16: Int = 2 * 1024
    /// Single lines longer than this force effective soft word-wrap so TextKit 1 never creates
    /// multi-million-pixel-wide frames or redraws hundreds of thousands of glyphs per frame.
    static let ultraLongLineAutoWrapUTF16: Int = 4 * 1024
    /// Files smaller than this are syntax-highlighted synchronously to avoid a plain-text flash.
    static let syncHighlightMaxUTF8: Int = 80_000
}

#if canImport(AppKit)
/// Internal AppKit code viewer container exposed for unit & visual rendering verification.
/// Uses a dedicated clipped sibling `CodeLineGutterView` next to `NSScrollView` instead of `NSRulerView`
/// so macOS 14+/26 unclipped `_NSRulerContentView` / `NSHardPocketView` layers can never obscure code or header chrome.
@MainActor
final class MacCodeEditorView: NSView {
    let scrollView: NSScrollView
    let textView: HighlightableCodeTextView
    let gutter: CodeLineGutterView

    private var highlightTask: Task<Void, Never>?
    private var lastRenderKey: RenderKey?
    private var currentWordWrap: Bool = false
    private var currentFontSize: CGFloat = 13
    private var currentFontFamily: String?
    private var isDark: Bool = true
    private var gutterWidth: CGFloat = 46

    private var currentTextUTF16Count: Int = 0
    private var currentLineCount: Int = 1
    private var currentMaxLineUTF16: Int = 0
    private var currentHasTokenizableLine: Bool = false
    private var cachedMaxUnwrappedLineWidth: CGFloat = 0
    private var lastViewportSize: NSSize = .zero

    /// Whether effective word wrap is active (user preference OR automatic protection for ultra-long lines).
    var isEffectiveWordWrapActive: Bool {
        currentWordWrap || currentMaxLineUTF16 > CodePreviewThresholds.ultraLongLineAutoWrapUTF16
    }

    private struct RenderKey: Equatable {
        let contentID: UUID
        let isFormatted: Bool
        let textUTF16Count: Int
        let fileExtension: String
        let highlightLine: Int?
        let fontSize: CGFloat
        let fontFamily: String?
        let isDark: Bool
    }

    init() {
        // Build an explicit TextKit 1 stack with non-zero frame, non-contiguous layout, and unbounded maxSize.
        // Calling `NSTextView()` (init(frame: .zero)) leaves `maxSize = .zero` and defaults to TextKit 2,
        // which causes NSTextView to collapse to 0x0 inside NSScrollView.
        let textStorage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        layoutManager.allowsNonContiguousLayout = true
        textStorage.addLayoutManager(layoutManager)

        let textContainer = NSTextContainer(
            size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        )
        textContainer.widthTracksTextView = false
        textContainer.heightTracksTextView = false
        layoutManager.addTextContainer(textContainer)

        let tv = HighlightableCodeTextView(
            frame: NSRect(x: 0, y: 0, width: 750, height: 600),
            textContainer: textContainer
        )
        tv.minSize = NSSize(width: 0, height: 0)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.isEditable = false
        tv.isSelectable = true
        tv.isRichText = true
        tv.usesFindBar = true
        tv.isIncrementalSearchingEnabled = true
        tv.allowsUndo = false
        tv.textContainerInset = NSSize(width: 12, height: 10)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = []
        tv.drawsBackground = true
        tv.postsFrameChangedNotifications = true

        let sv = NSScrollView(frame: NSRect(x: 46, y: 0, width: 754, height: 600))
        sv.hasVerticalScroller = true
        sv.hasHorizontalScroller = true
        sv.autohidesScrollers = true
        sv.borderType = .noBorder
        sv.drawsBackground = true
        sv.automaticallyAdjustsContentInsets = false
        sv.contentInsets = NSEdgeInsetsZero
        sv.clipsToBounds = true
        sv.contentView.postsBoundsChangedNotifications = true
        sv.contentView.postsFrameChangedNotifications = true
        sv.documentView = tv

        let gutterView = CodeLineGutterView(scrollView: sv, textView: tv)
        tv.gutter = gutterView

        self.scrollView = sv
        self.textView = tv
        self.gutter = gutterView

        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        self.clipsToBounds = true
        self.wantsLayer = true
        self.layer?.masksToBounds = true

        addSubview(gutterView)
        addSubview(sv)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(viewportFrameChanged),
            name: NSView.frameDidChangeNotification,
            object: sv.contentView
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        highlightTask?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        layoutPanes()
        let viewport = scrollView.contentView.bounds.size
        if abs(viewport.width - lastViewportSize.width) >= 1 || abs(viewport.height - lastViewportSize.height) >= 1 {
            lastViewportSize = viewport
            syncLayoutGeometry()
        }
    }

    @objc private func viewportFrameChanged() {
        let viewport = scrollView.contentView.bounds.size
        if abs(viewport.width - lastViewportSize.width) >= 1 || abs(viewport.height - lastViewportSize.height) >= 1 {
            lastViewportSize = viewport
            syncLayoutGeometry()
        }
    }

    private func layoutPanes() {
        let b = bounds
        let gw = min(gutterWidth, max(32, b.width * 0.35))
        let gutterFrame = NSRect(x: 0, y: 0, width: gw, height: b.height)
        let scrollFrame = NSRect(x: gw, y: 0, width: max(0, b.width - gw), height: b.height)
        if gutter.frame != gutterFrame {
            gutter.frame = gutterFrame
        }
        if scrollView.frame != scrollFrame {
            scrollView.frame = scrollFrame
        }
    }

    /// Opens `NSTextView`'s built-in Find Bar (`⌘F`), even if the user hasn't clicked inside the text view yet.
    func openFindBar() {
        window?.makeFirstResponder(textView)
        let item = NSMenuItem()
        item.tag = NSTextFinder.Action.showFindInterface.rawValue
        textView.performFindPanelAction(item)
    }

    /// Dismisses the Find Bar on `Esc` if visible, returning `true` when consumed so `Esc` doesn't close the panel.
    func dismissFindBarIfVisible() -> Bool {
        guard scrollView.isFindBarVisible else { return false }
        let item = NSMenuItem()
        item.tag = NSTextFinder.Action.hideFindInterface.rawValue
        textView.performFindPanelAction(item)
        window?.makeFirstResponder(textView)
        return true
    }

    func apply(
        contentID: UUID = UUID(),
        isFormatted: Bool = false,
        text: String,
        fileExtension: String,
        highlightLine: Int?,
        fontSize: CGFloat,
        wordWrap: Bool,
        fontFamily: String?,
        isDark: Bool
    ) {
        self.isDark = isDark
        self.currentFontSize = fontSize
        self.currentFontFamily = fontFamily

        let bg = isDark
            ? NSColor(srgbRed: 0x18 / 255.0, green: 0x1A / 255.0, blue: 0x1E / 255.0, alpha: 1)
            : NSColor(srgbRed: 0xFB / 255.0, green: 0xFB / 255.0, blue: 0xFA / 255.0, alpha: 1)
        layer?.backgroundColor = bg.cgColor
        scrollView.backgroundColor = bg
        textView.backgroundColor = bg
        gutter.isDark = isDark
        gutter.highlightLine = highlightLine
        gutter.fontSize = fontSize
        textView.highlightedLineNumber = highlightLine

        let wordWrapChanged = (currentWordWrap != wordWrap)
        if wordWrapChanged {
            currentWordWrap = wordWrap
        }

        let key = RenderKey(
            contentID: contentID,
            isFormatted: isFormatted,
            textUTF16Count: text.utf16.count,
            fileExtension: fileExtension,
            highlightLine: highlightLine,
            fontSize: fontSize,
            fontFamily: fontFamily,
            isDark: isDark
        )
        if key == lastRenderKey {
            if wordWrapChanged {
                syncLayoutGeometry()
            }
            return
        }
        lastRenderKey = key

        highlightTask?.cancel()

        // Highlight files under 80 KB synchronously in <3 ms for zero flash;
        // larger files display plain text immediately (using the exact same non-ligature preview font)
        // and swap in syntax highlighting off-main-thread when tokenizable lines exist.
        if text.utf8.count < CodePreviewThresholds.syncHighlightMaxUTF8 {
            let attr = SyntaxHighlighter.highlightDocument(
                text,
                fileExtension: fileExtension,
                isDark: isDark,
                fontSize: fontSize,
                fontName: fontFamily
            )
            applyAttributedText(attr, expectedKey: key, highlightLine: highlightLine, scrollToHighlight: true, rebuildMetrics: true)
        } else {
            let plainFont = SyntaxHighlighter.resolvePreviewFont(size: fontSize, name: fontFamily)
            let fg = isDark ? NSColor(white: 0.85, alpha: 1) : NSColor(white: 0.14, alpha: 1)
            let para = NSMutableParagraphStyle()
            para.lineHeightMultiple = 1.28
            let plain = NSAttributedString(string: text, attributes: [
                .font: plainFont,
                .foregroundColor: fg,
                .paragraphStyle: para,
            ])
            applyAttributedText(plain, expectedKey: key, highlightLine: highlightLine, scrollToHighlight: true, rebuildMetrics: true)

            // If no line within `maxTokenizeUTF16` is short enough to tokenize (e.g. a 512 KB single-line
            // minified file with or without trailing newline), skip the background pass & second layout.
            guard currentHasTokenizableLine else { return }

            let textCopy = text
            let extCopy = fileExtension
            highlightTask = Task { [weak self] in
                let boxed = await Task.detached(priority: .userInitiated) {
                    UncheckedAttributedBox(
                        value: SyntaxHighlighter.highlightDocument(
                            textCopy,
                            fileExtension: extCopy,
                            isDark: isDark,
                            fontSize: fontSize,
                            fontName: fontFamily
                        )
                    )
                }.value
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.lastRenderKey == key else { return }
                    self.applyAttributedText(boxed.value, expectedKey: key, highlightLine: highlightLine, scrollToHighlight: false, rebuildMetrics: false)
                }
            }
        }
    }

    func syncLayoutGeometry() {
        let viewport = scrollView.contentView.bounds.size
        let minW = max(viewport.width, 100)
        let minH = max(viewport.height, 100)
        lastViewportSize = viewport

        let effectiveWrap = isEffectiveWordWrapActive
        scrollView.hasHorizontalScroller = !effectiveWrap
        textView.minSize = NSSize(width: minW, height: minH)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)

        guard let container = textView.textContainer, let lm = textView.layoutManager else { return }
        let inset = textView.textContainerInset

        if effectiveWrap {
            textView.isHorizontallyResizable = false
            container.widthTracksTextView = true
            let desiredContainerW = max(60, minW - inset.width * 2)
            if abs(container.containerSize.width - desiredContainerW) >= 1 {
                container.containerSize = NSSize(
                    width: desiredContainerW,
                    height: CGFloat.greatestFiniteMagnitude
                )
            }
            if abs(textView.frame.width - minW) >= 1 {
                textView.setFrameSize(NSSize(width: minW, height: max(textView.frame.height, minH)))
            }
        } else {
            // Keep `isHorizontallyResizable = false` while `widthTracksTextView = false` and
            // `containerSize.width = .greatestFiniteMagnitude`: lines never wrap, and AppKit's
            // non-contiguous layout auto-sizing won't clobber our explicit widest-line frame width on scroll.
            textView.isHorizontallyResizable = false
            container.widthTracksTextView = false
            if container.containerSize.width != CGFloat.greatestFiniteMagnitude {
                container.containerSize = NSSize(
                    width: CGFloat.greatestFiniteMagnitude,
                    height: CGFloat.greatestFiniteMagnitude
                )
            }
        }

        let useExactFullLayout = currentTextUTF16Count <= CodePreviewThresholds.fullLayoutMaxUTF16
            && currentMaxLineUTF16 <= CodePreviewThresholds.fullLayoutMaxLineUTF16

        let targetW: CGFloat
        let targetH: CGFloat

        if useExactFullLayout {
            lm.ensureLayout(for: container)
            let used = lm.usedRect(for: container)
            targetW = effectiveWrap
                ? minW
                : max(minW, ceil(used.width + inset.width * 2 + 16))
            targetH = max(minH, ceil(used.height + inset.height * 2 + 16))
        } else {
            var visible = scrollView.documentVisibleRect
            if visible.width <= 0 || visible.height <= 0 {
                visible = NSRect(x: 0, y: 0, width: minW, height: minH)
            }
            let layoutRect = NSRect(
                x: visible.origin.x,
                y: max(0, visible.origin.y - 200),
                width: max(visible.width, minW),
                height: max(visible.height, minH) + 400
            )
            lm.ensureLayout(forBoundingRect: layoutRect, in: container)
            let used = lm.usedRect(for: container)
            targetW = effectiveWrap
                ? minW
                : max(minW, ceil(cachedMaxUnwrappedLineWidth + inset.width * 2 + 24))
            targetH = max(minH, ceil(used.height + inset.height * 2 + 16))
        }

        if abs(textView.frame.width - targetW) >= 1 || abs(textView.frame.height - targetH) >= 1 {
            textView.setFrameSize(NSSize(width: targetW, height: targetH))
        }
        textView.needsDisplay = true
        gutter.needsDisplay = true
    }

    private func applyAttributedText(
        _ attr: NSAttributedString,
        expectedKey: RenderKey,
        highlightLine: Int?,
        scrollToHighlight: Bool,
        rebuildMetrics: Bool
    ) {
        let savedScroll = scrollView.contentView.bounds.origin
        textView.textStorage?.setAttributedString(attr)

        if rebuildMetrics {
            let str = attr.string
            let metrics = gutter.rebuildLineStarts(for: str)
            currentTextUTF16Count = (str as NSString).length
            currentLineCount = metrics.lineCount
            currentMaxLineUTF16 = metrics.maxLineUTF16
            currentHasTokenizableLine = metrics.hasTokenizableLine
            cachedMaxUnwrappedLineWidth = estimateMaxLineWidth(in: str, metrics: metrics)

            if abs(gutterWidth - metrics.gutterWidth) >= 1 {
                gutterWidth = metrics.gutterWidth
                layoutPanes()
            }
        }

        // Reset scroll to top BEFORE viewport layout when switching documents/modes so
        // `syncLayoutGeometry()` never forces deep layout at a stale scroll offset from the previous file.
        if scrollToHighlight && (highlightLine ?? 0) <= 0 {
            scrollView.contentView.scroll(to: .zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }

        syncLayoutGeometry()

        if scrollToHighlight, let targetLine = highlightLine, targetLine > 0 {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.lastRenderKey == expectedKey else { return }
                self.scrollToLine(targetLine)
            }
        } else if scrollToHighlight {
            scrollView.contentView.scroll(to: .zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
            gutter.needsDisplay = true
        } else {
            scrollView.contentView.scroll(to: savedScroll)
            scrollView.reflectScrolledClipView(scrollView.contentView)
            gutter.needsDisplay = true
        }
    }

    private func estimateMaxLineWidth(in text: String, metrics: LineScanMetrics) -> CGFloat {
        guard metrics.maxLineUTF16 > 0,
              metrics.maxLineUTF16 <= CodePreviewThresholds.ultraLongLineAutoWrapUTF16
        else { return 0 }

        let font = SyntaxHighlighter.resolvePreviewFont(size: currentFontSize, name: currentFontFamily)
        let ns = text as NSString
        let boundsRange = NSRange(location: 0, length: ns.length)

        func measure(_ candidate: NSRange) -> CGFloat {
            let safe = NSIntersectionRange(candidate, boundsRange)
            guard safe.length > 0 else { return 0 }
            let sample = ns.substring(with: safe) as NSString
            return ceil(sample.size(withAttributes: [.font: font]).width)
        }

        var maxWidth = measure(metrics.widestLineRange)
        if metrics.longestUTF16LineRange != metrics.widestLineRange {
            maxWidth = max(maxWidth, measure(metrics.longestUTF16LineRange))
        }
        return maxWidth
    }

    private func scrollToLine(_ targetLine: Int) {
        guard let range = gutter.characterRange(forLine: targetLine) else { return }
        guard let lm = textView.layoutManager, let tc = textView.textContainer else {
            textView.scrollRangeToVisible(range)
            return
        }

        let totalUTF16 = (textView.string as NSString).length
        let lineRect: NSRect
        if range.location < totalUTF16 {
            // Lay out and center on the START fragment of the target line so ultra-long wrapped
            // lines jump to the beginning of the line (y=0) without forcing full-line layout.
            let anchorRange = NSRange(location: range.location, length: 1)
            lm.ensureLayout(forCharacterRange: anchorRange)
            let glyphIndex = lm.glyphIndexForCharacter(at: anchorRange.location)
            guard glyphIndex < lm.numberOfGlyphs else { return }
            lineRect = lm.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)
        } else {
            lineRect = lm.extraLineFragmentRect
        }

        // Refresh textView height from non-contiguous layout's updated usedRect before scrolling
        // so NSClipView doesn't clamp above a deep target line.
        let inset = textView.textContainerInset
        let used = lm.usedRect(for: tc)
        let neededH = max(
            textView.frame.height,
            ceil(used.height + inset.height * 2 + 16),
            ceil(lineRect.maxY + inset.height * 2 + 16)
        )
        if neededH - textView.frame.height >= 1 {
            textView.setFrameSize(NSSize(width: textView.frame.width, height: neededH))
        }

        let visibleH = scrollView.contentView.bounds.height
        let centeredY = max(0, lineRect.midY + inset.height - visibleH / 2)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: centeredY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        gutter.needsDisplay = true
    }
}

private struct MacCodeTextView: NSViewRepresentable {
    let contentID: UUID
    let isFormatted: Bool
    let text: String
    let fileExtension: String
    let highlightLine: Int?
    let fontSize: CGFloat
    let wordWrap: Bool
    let fontFamily: String?
    let isDark: Bool

    func makeNSView(context: Context) -> MacCodeEditorView {
        let editor = MacCodeEditorView()
        editor.apply(
            contentID: contentID,
            isFormatted: isFormatted,
            text: text,
            fileExtension: fileExtension,
            highlightLine: highlightLine,
            fontSize: fontSize,
            wordWrap: wordWrap,
            fontFamily: fontFamily,
            isDark: isDark
        )
        return editor
    }

    func updateNSView(_ editor: MacCodeEditorView, context: Context) {
        editor.apply(
            contentID: contentID,
            isFormatted: isFormatted,
            text: text,
            fileExtension: fileExtension,
            highlightLine: highlightLine,
            fontSize: fontSize,
            wordWrap: wordWrap,
            fontFamily: fontFamily,
            isDark: isDark
        )
    }
}

private struct UncheckedAttributedBox: @unchecked Sendable {
    let value: NSAttributedString
}

final class HighlightableCodeTextView: NSTextView {
    weak var gutter: CodeLineGutterView?
    var highlightedLineNumber: Int? {
        didSet { needsDisplay = true }
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let target = highlightedLineNumber, target > 0,
              let gutter,
              let charRange = gutter.characterRange(forLine: target),
              let lm = layoutManager,
              let tc = textContainer,
              lm.numberOfGlyphs > 0
        else { return }

        // Normalize dirty rect to text-container coords starting at x=0 so horizontal scrolling past
        // a short highlighted line keeps the full-width highlight bar visible, and intersect with
        // `visChars` so ultra-long wrapped lines only measure visible fragments.
        let insetY = textContainerInset.height
        let containerQuery = NSRect(
            x: 0,
            y: max(0, rect.minY - insetY),
            width: max(bounds.width, rect.maxX),
            height: rect.height + insetY * 2
        )
        let visGlyphs = lm.glyphRange(forBoundingRect: containerQuery, in: tc)
        guard visGlyphs.length > 0 else { return }
        let visChars = lm.characterRange(forGlyphRange: visGlyphs, actualGlyphRange: nil)
        let visibleTargetChars = NSIntersectionRange(charRange, visChars)
        guard visibleTargetChars.length > 0 else { return }

        let glyphRange = lm.glyphRange(forCharacterRange: visibleTargetChars, actualCharacterRange: nil)
        guard glyphRange.length > 0 else { return }
        let lineRect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
        let drawRect = NSRect(
            x: bounds.minX,
            y: lineRect.minY + insetY,
            width: bounds.width,
            height: lineRect.height
        )
        if drawRect.intersects(rect) {
            NSColor.controlAccentColor.withAlphaComponent(0.18).setFill()
            drawRect.fill()
        }
    }
}

/// Fast, strictly clipped sibling `NSView` drawing monospaced line numbers synced to `NSScrollView` at 120fps.
/// Immune to macOS 14+/26 `NSRulerView` unclipped `ContentLayer` / `NSHardPocketView` overlap glitches.
final class CodeLineGutterView: NSView {
    private weak var scrollView: NSScrollView?
    private weak var textView: NSTextView?
    private var lineStarts: [Int] = [0]

    var isDark: Bool = true {
        didSet { if isDark != oldValue { needsDisplay = true } }
    }
    var highlightLine: Int? {
        didSet { if highlightLine != oldValue { needsDisplay = true } }
    }
    var fontSize: CGFloat = 13 {
        didSet { if fontSize != oldValue { needsDisplay = true } }
    }

    init(scrollView: NSScrollView, textView: NSTextView) {
        self.scrollView = scrollView
        self.textView = textView
        super.init(frame: NSRect(x: 0, y: 0, width: 46, height: 600))
        self.clipsToBounds = true
        self.wantsLayer = true
        self.layer?.masksToBounds = true

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(invalidateGutter),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(invalidateGutter),
            name: NSView.frameDidChangeNotification,
            object: textView
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    @objc private func invalidateGutter() {
        needsDisplay = true
    }

    @discardableResult
    fileprivate func rebuildLineStarts(for text: String) -> LineScanMetrics {
        let metrics = CodeLineScanner.scan(text, gutterDigitWidth: 8.2, gutterPadding: 20)
        lineStarts = metrics.lineStarts
        needsDisplay = true
        return metrics
    }

    func characterRange(forLine lineNumber: Int) -> NSRange? {
        let idx = lineNumber - 1
        guard lineStarts.indices.contains(idx), let tv = textView else { return nil }
        let start = lineStarts[idx]
        let end = (idx + 1 < lineStarts.count) ? lineStarts[idx + 1] : (tv.string as NSString).length
        return NSRange(location: start, length: max(0, end - start))
    }

    private func lineNumber(forCharIndex index: Int) -> Int {
        var lo = 0
        var hi = lineStarts.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if lineStarts[mid] <= index {
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return max(1, hi + 1)
    }

    override func draw(_ dirtyRect: NSRect) {
        let drawBounds = dirtyRect.intersection(bounds)
        guard !drawBounds.isEmpty else { return }

        let bg = isDark
            ? NSColor(srgbRed: 0x15 / 255.0, green: 0x17 / 255.0, blue: 0x1B / 255.0, alpha: 1)
            : NSColor(srgbRed: 0xF3 / 255.0, green: 0xF3 / 255.0, blue: 0xF1 / 255.0, alpha: 1)
        bg.setFill()
        drawBounds.fill()

        let dividerColor = isDark
            ? NSColor(white: 1.0, alpha: 0.08)
            : NSColor(white: 0.0, alpha: 0.08)
        dividerColor.setFill()
        NSRect(x: bounds.maxX - 1, y: drawBounds.minY, width: 1, height: drawBounds.height).fill()

        guard let textView,
              let lm = textView.layoutManager,
              let tc = textView.textContainer
        else { return }

        let gutterFont = NSFont.monospacedDigitSystemFont(ofSize: max(10, fontSize - 1.5), weight: .regular)
        let normalColor = isDark
            ? NSColor(white: 0.62, alpha: 0.72)
            : NSColor(white: 0.42, alpha: 0.80)
        let accentColor = NSColor.controlAccentColor
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .right

        let insetY = textView.textContainerInset.height

        // Offset by Find Bar height if the scroll view's top find bar is currently open!
        let findBarOffsetY: CGFloat
        if let sv = scrollView, sv.isFindBarVisible, let findView = sv.findBarView {
            findBarOffsetY = findView.frame.height
        } else {
            findBarOffsetY = 0
        }

        // Empty file -> cleanly show line "1"
        guard lm.numberOfGlyphs > 0 else {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: gutterFont,
                .foregroundColor: normalColor,
                .paragraphStyle: paragraph,
            ]
            let label = "1" as NSString
            let drawRect = NSRect(x: 4, y: insetY + findBarOffsetY + 1, width: bounds.width - 13, height: fontSize * 1.4)
            label.draw(in: drawRect, withAttributes: attrs)
            return
        }

        let visibleRect = scrollView?.documentVisibleRect ?? textView.visibleRect
        // Query from x=0 across the full text width in text-container coordinates so scrolling
        // horizontally past short lines never hides their line numbers from the gutter.
        let containerQuery = NSRect(
            x: 0,
            y: max(0, visibleRect.minY - insetY),
            width: max(textView.bounds.width, visibleRect.maxX),
            height: visibleRect.height + insetY * 2
        )
        let glyphRange = lm.glyphRange(forBoundingRect: containerQuery, in: tc)
        guard glyphRange.length > 0 else { return }
        let charRange = lm.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)

        let startLine = lineNumber(forCharIndex: charRange.location)
        let endChar = NSMaxRange(charRange)
        let totalUTF16 = (textView.string as NSString).length

        var idx = startLine - 1
        while idx < lineStarts.count {
            let lineCharStart = lineStarts[idx]
            if lineCharStart > endChar && idx > startLine - 1 { break }

            let lineFragment: NSRect
            if lineCharStart >= totalUTF16 {
                // Trailing empty line after final `\n`
                lineFragment = lm.extraLineFragmentRect
                if lineFragment.height <= 0 { break }
            } else {
                let glyphIndex = lm.glyphIndexForCharacter(at: lineCharStart)
                guard glyphIndex < lm.numberOfGlyphs else { break }
                var effectiveRange = NSRange(location: 0, length: 0)
                lineFragment = lm.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: &effectiveRange, withoutAdditionalLayout: true)
                if lineFragment.height <= 0 {
                    idx += 1
                    continue
                }
            }

            let y = lineFragment.minY + insetY - visibleRect.minY + findBarOffsetY
            if y + lineFragment.height >= drawBounds.minY && y <= drawBounds.maxY {
                let lineNum = idx + 1
                let isHighlighted = (lineNum == highlightLine)
                if isHighlighted {
                    NSColor.controlAccentColor.withAlphaComponent(0.18).setFill()
                    NSRect(x: 0, y: y, width: bounds.width - 1, height: lineFragment.height).fill()
                }
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: gutterFont,
                    .foregroundColor: isHighlighted ? accentColor : normalColor,
                    .paragraphStyle: paragraph,
                ]
                let label = "\(lineNum)" as NSString
                let drawRect = NSRect(x: 4, y: y + 1, width: bounds.width - 13, height: lineFragment.height)
                label.draw(in: drawRect, withAttributes: attrs)
            }
            idx += 1
        }
    }
}
#else
private struct IOSUncheckedAttributedBox: @unchecked Sendable {
    let value: NSAttributedString
}

/// Native UIKit TextKit 1 code previewer with synced 120fps line-number gutter, live Word Wrap
/// toggling, non-contiguous layout, off-main-thread syntax highlighting, multi-line selection,
/// target-line highlighting, and native iOS Find Navigator (`UIFindInteraction`).
private struct IOSCodeTextView: UIViewRepresentable {
    let contentID: UUID
    let isFormatted: Bool
    let text: String
    let fileExtension: String
    let highlightLine: Int?
    let fontSize: CGFloat
    let wordWrap: Bool
    let fontFamily: String?
    let isDark: Bool
    let findTriggerToken: UInt64

    func makeUIView(context: Context) -> IOSCodeEditorView {
        let editor = IOSCodeEditorView()
        editor.apply(
            contentID: contentID,
            isFormatted: isFormatted,
            text: text,
            fileExtension: fileExtension,
            highlightLine: highlightLine,
            fontSize: fontSize,
            wordWrap: wordWrap,
            fontFamily: fontFamily,
            isDark: isDark
        )
        return editor
    }

    func updateUIView(_ editor: IOSCodeEditorView, context: Context) {
        editor.apply(
            contentID: contentID,
            isFormatted: isFormatted,
            text: text,
            fileExtension: fileExtension,
            highlightLine: highlightLine,
            fontSize: fontSize,
            wordWrap: wordWrap,
            fontFamily: fontFamily,
            isDark: isDark
        )
        if context.coordinator.lastFindToken != findTriggerToken {
            context.coordinator.lastFindToken = findTriggerToken
            if findTriggerToken > 0 {
                editor.openFindBar()
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(initialFindToken: findTriggerToken)
    }

    final class Coordinator {
        var lastFindToken: UInt64
        init(initialFindToken: UInt64) {
            self.lastFindToken = initialFindToken
        }
    }
}

@MainActor
private final class IOSCodeEditorView: UIView, UITextViewDelegate {
    private let textStorage = NSTextStorage()
    private let layoutManager = NSLayoutManager()
    private let textContainer: NSTextContainer
    private let textView: UITextView
    private let gutter: IOSCodeLineGutterView
    private let highlightStrip = UIView()

    private var highlightTask: Task<Void, Never>?
    private var lastRenderKey: RenderKey?
    private var currentWordWrap: Bool = true
    private var currentFontSize: CGFloat = 13
    private var currentFontFamily: String?
    private var currentHighlightLine: Int?
    private var pendingScrollToHighlightLine: Int?
    private var isDark: Bool = true
    private var gutterWidth: CGFloat = 40
    private var lastBoundsSize: CGSize = .zero

    private var currentTextUTF16Count: Int = 0
    private var currentLineCount: Int = 1
    private var currentMaxLineUTF16: Int = 0
    private var currentHasTokenizableLine: Bool = false
    private var cachedMaxUnwrappedLineWidth: CGFloat = 0

    private var isEffectiveWordWrapActive: Bool {
        currentWordWrap || currentMaxLineUTF16 > CodePreviewThresholds.ultraLongLineAutoWrapUTF16
    }

    private struct RenderKey: Equatable {
        let contentID: UUID
        let isFormatted: Bool
        let textUTF16Count: Int
        let fileExtension: String
        let highlightLine: Int?
        let fontSize: CGFloat
        let fontFamily: String?
        let isDark: Bool
    }

    override init(frame: CGRect) {
        layoutManager.allowsNonContiguousLayout = true
        textStorage.addLayoutManager(layoutManager)
        textContainer = NSTextContainer(size: CGSize(width: 320, height: CGFloat.greatestFiniteMagnitude))
        textContainer.lineFragmentPadding = 0
        textContainer.widthTracksTextView = false
        textContainer.heightTracksTextView = false
        layoutManager.addTextContainer(textContainer)

        textView = UITextView(frame: .zero, textContainer: textContainer)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isScrollEnabled = true
        textView.alwaysBounceVertical = true
        textView.alwaysBounceHorizontal = false
        textView.isFindInteractionEnabled = true
        textView.textContainerInset = UIEdgeInsets(top: 10, left: 10, bottom: 24, right: 12)
        textView.contentInsetAdjustmentBehavior = .never
        textView.autocorrectionType = .no
        textView.autocapitalizationType = .none
        textView.spellCheckingType = .no
        textView.dataDetectorTypes = []

        gutter = IOSCodeLineGutterView(textView: textView)

        super.init(frame: frame)
        clipsToBounds = true
        textView.delegate = self

        highlightStrip.isUserInteractionEnabled = false
        highlightStrip.isHidden = true
        textView.insertSubview(highlightStrip, at: 0)

        addSubview(gutter)
        addSubview(textView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        highlightTask?.cancel()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutPanes()
        if bounds.size != lastBoundsSize {
            lastBoundsSize = bounds.size
            syncLayoutGeometry()
        }
    }

    private func layoutPanes() {
        let gw = min(gutterWidth, max(28, bounds.width * 0.28))
        let gutterFrame = CGRect(x: 0, y: 0, width: gw, height: bounds.height)
        let tvFrame = CGRect(x: gw, y: 0, width: max(0, bounds.width - gw), height: bounds.height)
        if gutter.frame != gutterFrame {
            gutter.frame = gutterFrame
        }
        if textView.frame != tvFrame {
            textView.frame = tvFrame
        }
    }

    func openFindBar() {
        textView.becomeFirstResponder()
        textView.findInteraction?.presentFindNavigator(showingReplace: false)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if !isEffectiveWordWrapActive {
            let inset = textView.textContainerInset
            let minUnwrappedW = max(textView.bounds.width, ceil(cachedMaxUnwrappedLineWidth + inset.left + inset.right + 24))
            if textView.contentSize.width + 1 < minUnwrappedW {
                textView.contentSize = CGSize(width: minUnwrappedW, height: textView.contentSize.height)
            }
        }
        gutter.setNeedsDisplay()
    }

    func apply(
        contentID: UUID = UUID(),
        isFormatted: Bool = false,
        text: String,
        fileExtension: String,
        highlightLine: Int?,
        fontSize: CGFloat,
        wordWrap: Bool,
        fontFamily: String?,
        isDark: Bool
    ) {
        self.isDark = isDark
        self.currentFontSize = fontSize
        self.currentFontFamily = fontFamily
        self.currentHighlightLine = highlightLine

        let bg = isDark
            ? UIColor(red: 0x18 / 255.0, green: 0x1A / 255.0, blue: 0x1E / 255.0, alpha: 1)
            : UIColor(red: 0xFB / 255.0, green: 0xFB / 255.0, blue: 0xFA / 255.0, alpha: 1)
        backgroundColor = bg
        textView.backgroundColor = bg
        textView.indicatorStyle = isDark ? .white : .black
        highlightStrip.backgroundColor = tintColor.withAlphaComponent(isDark ? 0.22 : 0.14)

        gutter.isDark = isDark
        gutter.highlightLine = highlightLine
        gutter.fontSize = fontSize

        let wordWrapChanged = (currentWordWrap != wordWrap)
        if wordWrapChanged {
            currentWordWrap = wordWrap
        }

        let key = RenderKey(
            contentID: contentID,
            isFormatted: isFormatted,
            textUTF16Count: text.utf16.count,
            fileExtension: fileExtension,
            highlightLine: highlightLine,
            fontSize: fontSize,
            fontFamily: fontFamily,
            isDark: isDark
        )
        if key == lastRenderKey {
            if wordWrapChanged {
                syncLayoutGeometry()
            }
            return
        }
        lastRenderKey = key

        highlightTask?.cancel()

        if text.utf8.count < CodePreviewThresholds.syncHighlightMaxUTF8 {
            let attr = SyntaxHighlighter.highlightDocument(
                text,
                fileExtension: fileExtension,
                isDark: isDark,
                fontSize: fontSize,
                fontName: fontFamily
            )
            applyAttributedText(attr, expectedKey: key, highlightLine: highlightLine, scrollToHighlight: true, rebuildMetrics: true)
        } else {
            let plainFont = SyntaxHighlighter.resolvePreviewFont(size: fontSize, name: fontFamily)
            let fg = isDark ? UIColor(white: 0.85, alpha: 1) : UIColor(white: 0.14, alpha: 1)
            let para = NSMutableParagraphStyle()
            para.lineHeightMultiple = 1.28
            let plain = NSAttributedString(string: text, attributes: [
                .font: plainFont,
                .foregroundColor: fg,
                .paragraphStyle: para,
            ])
            applyAttributedText(plain, expectedKey: key, highlightLine: highlightLine, scrollToHighlight: true, rebuildMetrics: true)

            guard currentHasTokenizableLine else { return }

            let textCopy = text
            let extCopy = fileExtension
            highlightTask = Task { [weak self] in
                let boxed = await Task.detached(priority: .userInitiated) {
                    IOSUncheckedAttributedBox(
                        value: SyntaxHighlighter.highlightDocument(
                            textCopy,
                            fileExtension: extCopy,
                            isDark: isDark,
                            fontSize: fontSize,
                            fontName: fontFamily
                        )
                    )
                }.value
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.lastRenderKey == key else { return }
                    self.applyAttributedText(boxed.value, expectedKey: key, highlightLine: highlightLine, scrollToHighlight: false, rebuildMetrics: false)
                }
            }
        }
    }

    private func applyAttributedText(
        _ attr: NSAttributedString,
        expectedKey: RenderKey,
        highlightLine: Int?,
        scrollToHighlight: Bool,
        rebuildMetrics: Bool
    ) {
        let savedOffset = textView.contentOffset
        textStorage.setAttributedString(attr)

        if rebuildMetrics {
            let str = attr.string
            let metrics = gutter.rebuildLineStarts(for: str)
            currentTextUTF16Count = (str as NSString).length
            currentLineCount = metrics.lineCount
            currentMaxLineUTF16 = metrics.maxLineUTF16
            currentHasTokenizableLine = metrics.hasTokenizableLine
            cachedMaxUnwrappedLineWidth = estimateMaxLineWidth(in: str, metrics: metrics)

            if abs(gutterWidth - metrics.gutterWidth) >= 1 {
                gutterWidth = metrics.gutterWidth
                layoutPanes()
            }
        }

        if scrollToHighlight && (highlightLine ?? 0) <= 0 {
            pendingScrollToHighlightLine = nil
            textView.setContentOffset(.zero, animated: false)
        }

        syncLayoutGeometry()

        if scrollToHighlight, let targetLine = highlightLine, targetLine > 0 {
            pendingScrollToHighlightLine = targetLine
            if textView.bounds.width > 10 && textView.bounds.height > 10 {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.lastRenderKey == expectedKey, let pending = self.pendingScrollToHighlightLine else { return }
                    self.pendingScrollToHighlightLine = nil
                    self.scrollToLine(pending)
                }
            }
        } else if scrollToHighlight {
            pendingScrollToHighlightLine = nil
            textView.setContentOffset(.zero, animated: false)
            gutter.setNeedsDisplay()
        } else {
            textView.setContentOffset(savedOffset, animated: false)
            gutter.setNeedsDisplay()
        }
    }

    private func estimateMaxLineWidth(in text: String, metrics: LineScanMetrics) -> CGFloat {
        guard metrics.maxLineUTF16 > 0,
              metrics.maxLineUTF16 <= CodePreviewThresholds.ultraLongLineAutoWrapUTF16
        else { return 0 }

        let font = SyntaxHighlighter.resolvePreviewFont(size: currentFontSize, name: currentFontFamily)
        let ns = text as NSString
        let boundsRange = NSRange(location: 0, length: ns.length)

        func measure(_ candidate: NSRange) -> CGFloat {
            let safe = NSIntersectionRange(candidate, boundsRange)
            guard safe.length > 0 else { return 0 }
            let sample = ns.substring(with: safe) as NSString
            return ceil(sample.size(withAttributes: [.font: font]).width)
        }

        var maxWidth = measure(metrics.widestLineRange)
        if metrics.longestUTF16LineRange != metrics.widestLineRange {
            maxWidth = max(maxWidth, measure(metrics.longestUTF16LineRange))
        }
        return maxWidth
    }

    private func syncLayoutGeometry() {
        let tvSize = textView.bounds.size
        guard tvSize.width > 10 else { return }
        let inset = textView.textContainerInset
        let effectiveWrap = isEffectiveWordWrapActive

        if effectiveWrap {
            textView.showsHorizontalScrollIndicator = false
            textView.alwaysBounceHorizontal = false
            let desiredW = max(60, tvSize.width - inset.left - inset.right)
            if abs(textContainer.size.width - desiredW) >= 1 {
                textContainer.size = CGSize(
                    width: desiredW,
                    height: CGFloat.greatestFiniteMagnitude
                )
            }
        } else {
            textView.showsHorizontalScrollIndicator = true
            textView.alwaysBounceHorizontal = true
            if textContainer.size.width != CGFloat.greatestFiniteMagnitude {
                textContainer.size = CGSize(
                    width: CGFloat.greatestFiniteMagnitude,
                    height: CGFloat.greatestFiniteMagnitude
                )
            }
        }

        let useExactFullLayout = currentTextUTF16Count <= CodePreviewThresholds.fullLayoutMaxUTF16
            && currentMaxLineUTF16 <= CodePreviewThresholds.fullLayoutMaxLineUTF16

        let contentW: CGFloat
        let contentH: CGFloat

        if useExactFullLayout {
            layoutManager.ensureLayout(for: textContainer)
            let used = layoutManager.usedRect(for: textContainer)
            contentW = effectiveWrap
                ? tvSize.width
                : max(tvSize.width, ceil(used.width + inset.left + inset.right + 16))
            contentH = max(tvSize.height, ceil(used.height + inset.top + inset.bottom + 16))
        } else {
            let layoutRect = CGRect(
                x: max(0, textView.contentOffset.x),
                y: max(0, textView.contentOffset.y - 200),
                width: max(tvSize.width, 100),
                height: max(tvSize.height, 100) + 400
            )
            layoutManager.ensureLayout(forBoundingRect: layoutRect, in: textContainer)
            let used = layoutManager.usedRect(for: textContainer)
            contentW = effectiveWrap
                ? tvSize.width
                : max(tvSize.width, ceil(cachedMaxUnwrappedLineWidth + inset.left + inset.right + 24))
            contentH = max(tvSize.height, ceil(used.height + inset.top + inset.bottom + 16))
        }

        textView.contentSize = CGSize(width: contentW, height: contentH)
        if effectiveWrap && textView.contentOffset.x != 0 {
            textView.contentOffset.x = 0
        }
        updateHighlightStrip(contentWidth: contentW)
        if let pending = pendingScrollToHighlightLine, tvSize.height > 10 {
            pendingScrollToHighlightLine = nil
            scrollToLine(pending)
        }
        gutter.setNeedsDisplay()
    }

    private func updateHighlightStrip(contentWidth: CGFloat) {
        guard let target = currentHighlightLine, target > 0,
              let charRange = gutter.characterRange(forLine: target),
              layoutManager.numberOfGlyphs > 0
        else {
            highlightStrip.isHidden = true
            return
        }
        let totalUTF16 = (textView.text as NSString).length
        let rect: CGRect
        if charRange.length > CodePreviewThresholds.ultraLongLineAutoWrapUTF16, charRange.location < totalUTF16 {
            // Avoid forcing layout across hundreds of KB for an ultra-long wrapped line; highlight its opening fragment.
            let anchor = NSRange(location: charRange.location, length: 1)
            layoutManager.ensureLayout(forCharacterRange: anchor)
            let glyphIdx = layoutManager.glyphIndexForCharacter(at: anchor.location)
            guard glyphIdx < layoutManager.numberOfGlyphs else {
                highlightStrip.isHidden = true
                return
            }
            rect = layoutManager.lineFragmentRect(forGlyphAt: glyphIdx, effectiveRange: nil)
        } else {
            layoutManager.ensureLayout(forCharacterRange: charRange)
            let glyphRange = layoutManager.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
            guard glyphRange.length > 0 else {
                highlightStrip.isHidden = true
                return
            }
            rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
        }
        highlightStrip.frame = CGRect(
            x: 0,
            y: rect.minY + textView.textContainerInset.top,
            width: max(contentWidth, textView.bounds.width),
            height: max(rect.height, 16)
        )
        highlightStrip.isHidden = false
    }

    private func scrollToLine(_ targetLine: Int) {
        guard let range = gutter.characterRange(forLine: targetLine),
              layoutManager.numberOfGlyphs > 0
        else { return }
        let totalUTF16 = (textView.text as NSString).length
        let lineRect: CGRect
        if range.location < totalUTF16 {
            let anchor = NSRange(location: range.location, length: 1)
            layoutManager.ensureLayout(forCharacterRange: anchor)
            let glyphIdx = layoutManager.glyphIndexForCharacter(at: anchor.location)
            guard glyphIdx < layoutManager.numberOfGlyphs else { return }
            lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphIdx, effectiveRange: nil)
        } else {
            lineRect = layoutManager.extraLineFragmentRect
        }

        let inset = textView.textContainerInset
        let used = layoutManager.usedRect(for: textContainer)
        let neededH = max(
            textView.contentSize.height,
            ceil(used.height + inset.top + inset.bottom + 16),
            ceil(lineRect.maxY + inset.top + inset.bottom + 16)
        )
        if neededH - textView.contentSize.height >= 1 {
            textView.contentSize = CGSize(width: textView.contentSize.width, height: neededH)
        }

        let visibleH = textView.bounds.height
        let maxOffsetY = max(0, textView.contentSize.height - visibleH)
        let centeredY = min(maxOffsetY, max(0, lineRect.midY + inset.top - visibleH / 2))
        textView.setContentOffset(CGPoint(x: 0, y: centeredY), animated: false)
        gutter.setNeedsDisplay()
    }
}

private final class IOSCodeLineGutterView: UIView {
    private weak var textView: UITextView?
    private var lineStarts: [Int] = [0]

    var isDark: Bool = true {
        didSet { if isDark != oldValue { setNeedsDisplay() } }
    }
    var highlightLine: Int? {
        didSet { if highlightLine != oldValue { setNeedsDisplay() } }
    }
    var fontSize: CGFloat = 13 {
        didSet { if fontSize != oldValue { setNeedsDisplay() } }
    }

    init(textView: UITextView) {
        self.textView = textView
        super.init(frame: .zero)
        clipsToBounds = true
        contentMode = .redraw
        isOpaque = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @discardableResult
    fileprivate func rebuildLineStarts(for text: String) -> LineScanMetrics {
        let metrics = CodeLineScanner.scan(text, gutterDigitWidth: 7.6, gutterPadding: 14)
        lineStarts = metrics.lineStarts
        setNeedsDisplay()
        return metrics
    }

    func characterRange(forLine lineNumber: Int) -> NSRange? {
        let idx = lineNumber - 1
        guard lineStarts.indices.contains(idx), let tv = textView else { return nil }
        let start = lineStarts[idx]
        let end = (idx + 1 < lineStarts.count) ? lineStarts[idx + 1] : (tv.text as NSString).length
        return NSRange(location: start, length: max(0, end - start))
    }

    private func lineNumber(forCharIndex index: Int) -> Int {
        var lo = 0
        var hi = lineStarts.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if lineStarts[mid] <= index {
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return max(1, hi + 1)
    }

    override func draw(_ rect: CGRect) {
        let bg = isDark
            ? UIColor(red: 0x15 / 255.0, green: 0x17 / 255.0, blue: 0x1B / 255.0, alpha: 1)
            : UIColor(red: 0xF3 / 255.0, green: 0xF3 / 255.0, blue: 0xF1 / 255.0, alpha: 1)
        bg.setFill()
        UIRectFill(rect)

        let dividerColor = isDark
            ? UIColor(white: 1.0, alpha: 0.08)
            : UIColor(white: 0.0, alpha: 0.08)
        dividerColor.setFill()
        UIRectFill(CGRect(x: bounds.maxX - 0.5, y: rect.minY, width: 0.5, height: rect.height))

        guard let tv = textView else { return }
        let lm = tv.layoutManager
        let tc = tv.textContainer

        let gutterFont = UIFont.monospacedDigitSystemFont(ofSize: max(9.5, fontSize - 2), weight: .regular)
        let normalColor = isDark
            ? UIColor(white: 0.62, alpha: 0.72)
            : UIColor(white: 0.42, alpha: 0.80)
        let accentColor = tintColor ?? UIColor.systemBlue
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .right

        let insetTop = tv.textContainerInset.top
        let offsetY = tv.contentOffset.y

        guard lm.numberOfGlyphs > 0 else {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: gutterFont,
                .foregroundColor: normalColor,
                .paragraphStyle: paragraph,
            ]
            let label = "1" as NSString
            label.draw(
                in: CGRect(x: 2, y: insetTop - offsetY + 1, width: bounds.width - 8, height: fontSize * 1.4),
                withAttributes: attrs
            )
            return
        }

        let visibleInText = CGRect(
            x: 0,
            y: max(0, offsetY - insetTop),
            width: max(tv.bounds.width, tv.contentSize.width),
            height: tv.bounds.height + 40
        )
        let glyphRange = lm.glyphRange(forBoundingRect: visibleInText, in: tc)
        guard glyphRange.length > 0 else { return }
        let charRange = lm.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)

        let startLine = lineNumber(forCharIndex: charRange.location)
        let endChar = NSMaxRange(charRange)
        let totalUTF16 = (tv.text as NSString).length

        var idx = startLine - 1
        while idx < lineStarts.count {
            let lineCharStart = lineStarts[idx]
            if lineCharStart > endChar && idx > startLine - 1 { break }

            let lineFragment: CGRect
            if lineCharStart >= totalUTF16 {
                lineFragment = lm.extraLineFragmentRect
                if lineFragment.height <= 0 { break }
            } else {
                let glyphIndex = lm.glyphIndexForCharacter(at: lineCharStart)
                guard glyphIndex < lm.numberOfGlyphs else { break }
                var effectiveRange = NSRange(location: 0, length: 0)
                lineFragment = lm.lineFragmentRect(
                    forGlyphAt: glyphIndex,
                    effectiveRange: &effectiveRange,
                    withoutAdditionalLayout: true
                )
                if lineFragment.height <= 0 {
                    idx += 1
                    continue
                }
            }

            let y = lineFragment.minY + insetTop - offsetY
            if y + lineFragment.height >= rect.minY && y <= rect.maxY {
                let lineNum = idx + 1
                let isHighlighted = (lineNum == highlightLine)
                if isHighlighted {
                    accentColor.withAlphaComponent(isDark ? 0.22 : 0.14).setFill()
                    UIRectFill(CGRect(x: 0, y: y, width: bounds.width - 0.5, height: lineFragment.height))
                }
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: gutterFont,
                    .foregroundColor: isHighlighted ? accentColor : normalColor,
                    .paragraphStyle: paragraph,
                ]
                let label = "\(lineNum)" as NSString
                label.draw(
                    in: CGRect(x: 2, y: y + 1, width: bounds.width - 8, height: lineFragment.height),
                    withAttributes: attrs
                )
            }
            idx += 1
        }
    }
}
#endif
