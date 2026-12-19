import SwiftUI

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// High-performance Code & Text Preview pane:
/// - macOS: Clean container holding a clipped sibling `CodeLineGutterView` (`NSView`) beside an explicit
///   TextKit 1 `NSScrollView` + `HighlightableCodeTextView` — avoiding macOS 14+/26 unclipped `NSRulerView`
///   rendering bugs, supporting native `⌘F` Find Bar, off-main-thread highlighting, and `file:line` jump highlights!
/// - iOS: Responsive syntax-highlighted scrollable code view with line numbers and text selection.
struct CodePreviewPane: View {
    let content: TextPreviewContent
    let fontSize: CGFloat
    let wordWrap: Bool
    let fontFamily: String?
    let findTriggerToken: UInt64
    let onLoadFull: () -> Void

    init(
        content: TextPreviewContent,
        fontSize: CGFloat,
        wordWrap: Bool,
        fontFamily: String?,
        findTriggerToken: UInt64 = 0,
        onLoadFull: @escaping () -> Void
    ) {
        self.content = content
        self.fontSize = fontSize
        self.wordWrap = wordWrap
        self.fontFamily = fontFamily
        self.findTriggerToken = findTriggerToken
        self.onLoadFull = onLoadFull
    }

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            if content.isTruncated {
                HStack(spacing: 8) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Showing first \(FileMetadataFormatter.formatSize(UInt64(content.text.utf8.count), isDirectory: false)) of \(FileMetadataFormatter.formatSize(content.totalSize, isDirectory: false))")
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
                text: content.text,
                fileExtension: content.fileExtension,
                highlightLine: content.highlightLine,
                fontSize: fontSize,
                wordWrap: wordWrap,
                fontFamily: fontFamily,
                isDark: colorScheme == .dark
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            #else
            IOSCodeTextView(
                text: content.text,
                fileExtension: content.fileExtension,
                highlightLine: content.highlightLine,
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
    private var isDark: Bool = true
    private var gutterWidth: CGFloat = 46

    private struct RenderKey: Equatable {
        let textHash: Int
        let textCount: Int
        let fileExtension: String
        let highlightLine: Int?
        let fontSize: CGFloat
        let fontFamily: String?
        let isDark: Bool
    }

    init() {
        // Build an explicit TextKit 1 stack with non-zero frame and unbounded maxSize.
        // Calling `NSTextView()` (init(frame: .zero)) leaves `maxSize = .zero` and defaults to TextKit 2,
        // which causes NSTextView to collapse to 0x0 inside NSScrollView.
        let textStorage = NSTextStorage()
        let layoutManager = NSLayoutManager()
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
        tv.isHorizontallyResizable = true
        tv.autoresizingMask = [.width]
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
        syncLayoutGeometry()
    }

    @objc private func viewportFrameChanged() {
        syncLayoutGeometry()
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
        text: String,
        fileExtension: String,
        highlightLine: Int?,
        fontSize: CGFloat,
        wordWrap: Bool,
        fontFamily: String?,
        isDark: Bool
    ) {
        self.isDark = isDark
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

        if currentWordWrap != wordWrap {
            currentWordWrap = wordWrap
            syncLayoutGeometry()
        }

        let key = RenderKey(
            textHash: text.hashValue,
            textCount: text.utf16.count,
            fileExtension: fileExtension,
            highlightLine: highlightLine,
            fontSize: fontSize,
            fontFamily: fontFamily,
            isDark: isDark
        )
        guard key != lastRenderKey else { return }
        lastRenderKey = key

        highlightTask?.cancel()

        // Highlight files under 80 KB synchronously in <3ms for zero flash;
        // larger files display plain text immediately and swap in syntax highlighting off-main-thread.
        if text.utf8.count < 80_000 {
            let attr = SyntaxHighlighter.highlightDocument(
                text,
                fileExtension: fileExtension,
                isDark: isDark,
                fontSize: fontSize,
                fontName: fontFamily
            )
            applyAttributedText(attr, highlightLine: highlightLine, scrollToHighlight: true)
        } else {
            let plainFont = fontFamily.flatMap { NSFont(name: $0, size: fontSize) }
                ?? NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
            let fg = isDark ? NSColor(white: 0.85, alpha: 1) : NSColor(white: 0.14, alpha: 1)
            let para = NSMutableParagraphStyle()
            para.lineHeightMultiple = 1.28
            let plain = NSAttributedString(string: text, attributes: [
                .font: plainFont,
                .foregroundColor: fg,
                .paragraphStyle: para,
            ])
            applyAttributedText(plain, highlightLine: highlightLine, scrollToHighlight: true)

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
                    self.applyAttributedText(boxed.value, highlightLine: highlightLine, scrollToHighlight: false)
                }
            }
        }
    }

    func syncLayoutGeometry() {
        let viewport = scrollView.contentView.bounds.size
        let minW = max(viewport.width, 100)
        let minH = max(viewport.height, 100)

        scrollView.hasHorizontalScroller = !currentWordWrap
        textView.minSize = NSSize(width: minW, height: minH)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)

        guard let container = textView.textContainer, let lm = textView.layoutManager else { return }

        if currentWordWrap {
            textView.isHorizontallyResizable = false
            container.widthTracksTextView = true
            let insetW = textView.textContainerInset.width * 2
            container.containerSize = NSSize(
                width: max(60, minW - insetW),
                height: CGFloat.greatestFiniteMagnitude
            )
            if abs(textView.frame.width - minW) >= 1 {
                textView.setFrameSize(NSSize(width: minW, height: max(textView.frame.height, minH)))
            }
        } else {
            textView.isHorizontallyResizable = true
            container.widthTracksTextView = false
            container.containerSize = NSSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: CGFloat.greatestFiniteMagnitude
            )
        }

        lm.ensureLayout(for: container)
        let used = lm.usedRect(for: container)
        let inset = textView.textContainerInset
        let targetW = currentWordWrap
            ? minW
            : max(minW, ceil(used.width + inset.width * 2 + 16))
        let targetH = max(minH, ceil(used.height + inset.height * 2 + 16))

        if abs(textView.frame.width - targetW) >= 1 || abs(textView.frame.height - targetH) >= 1 {
            textView.setFrameSize(NSSize(width: targetW, height: targetH))
        }
        textView.needsDisplay = true
        gutter.needsDisplay = true
    }

    private func applyAttributedText(_ attr: NSAttributedString, highlightLine: Int?, scrollToHighlight: Bool) {
        let savedScroll = scrollView.contentView.bounds.origin
        textView.textStorage?.setAttributedString(attr)

        let neededGutterW = gutter.rebuildLineStarts(for: attr.string)
        if abs(gutterWidth - neededGutterW) >= 1 {
            gutterWidth = neededGutterW
            layoutPanes()
        }
        syncLayoutGeometry()

        if scrollToHighlight, let targetLine = highlightLine, targetLine > 0 {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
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

    private func scrollToLine(_ targetLine: Int) {
        guard let range = gutter.characterRange(forLine: targetLine) else { return }
        textView.scrollRangeToVisible(range)
        if let lm = textView.layoutManager, let tc = textView.textContainer {
            lm.ensureLayout(for: tc)
            let glyphRange = lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let lineRect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
            let visibleH = scrollView.contentView.bounds.height
            let centeredY = max(0, lineRect.midY + textView.textContainerInset.height - visibleH / 2)
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: centeredY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            gutter.needsDisplay = true
        }
    }
}

private struct MacCodeTextView: NSViewRepresentable {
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

        let glyphRange = lm.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
        let lineRect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
        let drawRect = NSRect(
            x: bounds.minX,
            y: lineRect.minY + textContainerInset.height,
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
    func rebuildLineStarts(for text: String) -> CGFloat {
        let ns = text as NSString
        var starts: [Int] = [0]
        let len = ns.length
        var pos = 0
        while pos < len {
            let nl = ns.range(of: "\n", options: [], range: NSRange(location: pos, length: len - pos))
            if nl.location == NSNotFound { break }
            let next = nl.location + 1
            if next <= len {
                starts.append(next)
            }
            pos = next
        }
        lineStarts = starts
        needsDisplay = true
        let digits = max(3, String(starts.count).count)
        return ceil(CGFloat(digits) * 8.2 + 20)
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
        let glyphRange = lm.glyphRange(forBoundingRect: visibleRect, in: tc)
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
/// toggling, off-main-thread syntax highlighting, multi-line selection, target-line highlighting,
/// and native iOS Find Navigator (`UIFindInteraction`).
private struct IOSCodeTextView: UIViewRepresentable {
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
    private var currentHighlightLine: Int?
    private var pendingScrollToHighlightLine: Int?
    private var isDark: Bool = true
    private var gutterWidth: CGFloat = 40
    private var lastBoundsSize: CGSize = .zero

    private struct RenderKey: Equatable {
        let textHash: Int
        let textCount: Int
        let fileExtension: String
        let highlightLine: Int?
        let fontSize: CGFloat
        let fontFamily: String?
        let isDark: Bool
    }

    override init(frame: CGRect) {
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
        gutter.setNeedsDisplay()
    }

    func apply(
        text: String,
        fileExtension: String,
        highlightLine: Int?,
        fontSize: CGFloat,
        wordWrap: Bool,
        fontFamily: String?,
        isDark: Bool
    ) {
        self.isDark = isDark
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

        if currentWordWrap != wordWrap {
            currentWordWrap = wordWrap
            syncLayoutGeometry()
        }

        let key = RenderKey(
            textHash: text.hashValue,
            textCount: text.utf16.count,
            fileExtension: fileExtension,
            highlightLine: highlightLine,
            fontSize: fontSize,
            fontFamily: fontFamily,
            isDark: isDark
        )
        guard key != lastRenderKey else { return }
        lastRenderKey = key

        highlightTask?.cancel()

        if text.utf8.count < 80_000 {
            let attr = SyntaxHighlighter.highlightDocument(
                text,
                fileExtension: fileExtension,
                isDark: isDark,
                fontSize: fontSize,
                fontName: fontFamily
            )
            applyAttributedText(attr, highlightLine: highlightLine, scrollToHighlight: true)
        } else {
            let plainFont = fontFamily.flatMap { UIFont(name: $0, size: fontSize) }
                ?? UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
            let fg = isDark ? UIColor(white: 0.85, alpha: 1) : UIColor(white: 0.14, alpha: 1)
            let para = NSMutableParagraphStyle()
            para.lineHeightMultiple = 1.28
            let plain = NSAttributedString(string: text, attributes: [
                .font: plainFont,
                .foregroundColor: fg,
                .paragraphStyle: para,
            ])
            applyAttributedText(plain, highlightLine: highlightLine, scrollToHighlight: true)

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
                    self.applyAttributedText(boxed.value, highlightLine: highlightLine, scrollToHighlight: false)
                }
            }
        }
    }

    private func applyAttributedText(_ attr: NSAttributedString, highlightLine: Int?, scrollToHighlight: Bool) {
        let savedOffset = textView.contentOffset
        textStorage.setAttributedString(attr)

        let neededGutterW = gutter.rebuildLineStarts(for: attr.string)
        if abs(gutterWidth - neededGutterW) >= 1 {
            gutterWidth = neededGutterW
            layoutPanes()
        }
        syncLayoutGeometry()

        if scrollToHighlight, let targetLine = highlightLine, targetLine > 0 {
            pendingScrollToHighlightLine = targetLine
            if textView.bounds.width > 10 && textView.bounds.height > 10 {
                DispatchQueue.main.async { [weak self] in
                    guard let self, let pending = self.pendingScrollToHighlightLine else { return }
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

    private func syncLayoutGeometry() {
        let tvSize = textView.bounds.size
        guard tvSize.width > 10 else { return }
        let inset = textView.textContainerInset

        if currentWordWrap {
            textView.showsHorizontalScrollIndicator = false
            textView.alwaysBounceHorizontal = false
            textContainer.size = CGSize(
                width: max(60, tvSize.width - inset.left - inset.right),
                height: CGFloat.greatestFiniteMagnitude
            )
        } else {
            textView.showsHorizontalScrollIndicator = true
            textView.alwaysBounceHorizontal = true
            textContainer.size = CGSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: CGFloat.greatestFiniteMagnitude
            )
        }

        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
        let contentW = currentWordWrap
            ? tvSize.width
            : max(tvSize.width, ceil(used.width + inset.left + inset.right + 16))
        let contentH = max(tvSize.height, ceil(used.height + inset.top + inset.bottom + 16))
        textView.contentSize = CGSize(width: contentW, height: contentH)
        if currentWordWrap && textView.contentOffset.x != 0 {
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
        let glyphRange = layoutManager.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
        let rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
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
        layoutManager.ensureLayout(for: textContainer)
        let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let lineRect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
        let visibleH = textView.bounds.height
        let maxOffsetY = max(0, textView.contentSize.height - visibleH)
        let centeredY = min(maxOffsetY, max(0, lineRect.midY + textView.textContainerInset.top - visibleH / 2))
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
    func rebuildLineStarts(for text: String) -> CGFloat {
        let ns = text as NSString
        var starts: [Int] = [0]
        let len = ns.length
        var pos = 0
        while pos < len {
            let nl = ns.range(of: "\n", options: [], range: NSRange(location: pos, length: len - pos))
            if nl.location == NSNotFound { break }
            let next = nl.location + 1
            if next <= len {
                starts.append(next)
            }
            pos = next
        }
        lineStarts = starts
        setNeedsDisplay()
        let digits = max(3, String(starts.count).count)
        return ceil(CGFloat(digits) * 7.6 + 14)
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
