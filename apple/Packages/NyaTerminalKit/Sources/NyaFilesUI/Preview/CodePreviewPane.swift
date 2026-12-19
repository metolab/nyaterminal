import SwiftUI

#if canImport(AppKit)
import AppKit
#endif

/// High-performance Code & Text Preview pane:
/// - macOS: Real AppKit `NSScrollView` + `NSTextView` + `LineNumberGutterView` (`NSRulerView`) + native `⌘F`
///   Find Bar + off-main-thread syntax highlighting + `file:line` jump highlight & smooth scroll-to-line!
/// - iOS: Responsive syntax-highlighted scrollable code view with line numbers and text selection.
struct CodePreviewPane: View {
    let content: TextPreviewContent
    let fontSize: CGFloat
    let wordWrap: Bool
    let fontFamily: String?
    let onLoadFull: () -> Void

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
                .background(Color.orange.opacity(0.10))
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
                isDark: colorScheme == .dark
            )
            #endif
        }
    }
}

#if canImport(AppKit)
private struct MacCodeTextView: NSViewRepresentable {
    let text: String
    let fileExtension: String
    let highlightLine: Int?
    let fontSize: CGFloat
    let wordWrap: Bool
    let fontFamily: String?
    let isDark: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = !wordWrap
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = true

        let textView = HighlightableCodeTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.allowsUndo = false
        textView.textContainerInset = NSSize(width: 10, height: 10)
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.drawsBackground = true

        scroll.documentView = textView

        let gutter = LineNumberGutterView(scrollView: scroll, textView: textView)
        scroll.verticalRulerView = gutter
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true

        context.coordinator.scrollView = scroll
        context.coordinator.textView = textView
        context.coordinator.gutter = gutter
        context.coordinator.apply(
            text: text,
            fileExtension: fileExtension,
            highlightLine: highlightLine,
            fontSize: fontSize,
            wordWrap: wordWrap,
            fontFamily: fontFamily,
            isDark: isDark
        )
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.apply(
            text: text,
            fileExtension: fileExtension,
            highlightLine: highlightLine,
            fontSize: fontSize,
            wordWrap: wordWrap,
            fontFamily: fontFamily,
            isDark: isDark
        )
    }

    @MainActor
    final class Coordinator {
        weak var scrollView: NSScrollView?
        weak var textView: HighlightableCodeTextView?
        weak var gutter: LineNumberGutterView?

        private var highlightTask: Task<Void, Never>?
        private var lastRenderKey: RenderKey?

        private struct RenderKey: Equatable {
            let textHash: Int
            let textCount: Int
            let fileExtension: String
            let highlightLine: Int?
            let fontSize: CGFloat
            let fontFamily: String?
            let isDark: Bool
        }

        deinit {
            highlightTask?.cancel()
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
            guard let scrollView, let textView, let gutter else { return }

            let bg = isDark
                ? NSColor(srgbRed: 0x18 / 255.0, green: 0x1A / 255.0, blue: 0x1E / 255.0, alpha: 1)
                : NSColor(srgbRed: 0xFB / 255.0, green: 0xFB / 255.0, blue: 0xFA / 255.0, alpha: 1)
            scrollView.backgroundColor = bg
            textView.backgroundColor = bg
            gutter.isDark = isDark
            gutter.highlightLine = highlightLine
            gutter.fontSize = fontSize
            textView.highlightedLineNumber = highlightLine

            // Configure wrap vs horizontal scroll cleanly
            scrollView.hasHorizontalScroller = !wordWrap
            if let container = textView.textContainer {
                if wordWrap {
                    textView.isHorizontallyResizable = false
                    container.widthTracksTextView = true
                    container.containerSize = NSSize(width: scrollView.contentSize.width, height: .greatestFiniteMagnitude)
                } else {
                    textView.isHorizontallyResizable = true
                    container.widthTracksTextView = false
                    container.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
                }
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

            // For smaller files (< 80 KB), highlight synchronously in <3ms for zero flash;
            // for larger files, show instant plain text and swap in syntax highlighting off-main-thread!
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

        private func applyAttributedText(_ attr: NSAttributedString, highlightLine: Int?, scrollToHighlight: Bool) {
            guard let textView, let gutter else { return }
            let savedScroll = scrollView?.contentView.bounds.origin ?? .zero
            textView.textStorage?.setAttributedString(attr)
            gutter.rebuildLineStarts(for: attr.string)
            gutter.needsDisplay = true

            if scrollToHighlight, let targetLine = highlightLine, targetLine > 0 {
                DispatchQueue.main.async { [weak textView, weak gutter] in
                    guard let textView, let gutter else { return }
                    if let range = gutter.characterRange(forLine: targetLine) {
                        textView.scrollRangeToVisible(range)
                        // Center the target line vertically inside the viewport when possible
                        if let lm = textView.layoutManager, let tc = textView.textContainer {
                            let glyphRange = lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                            let lineRect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
                            let visibleH = textView.enclosingScrollView?.contentView.bounds.height ?? 0
                            let centeredY = max(0, lineRect.midY + textView.textContainerInset.height - visibleH / 2)
                            textView.scroll(NSPoint(x: 0, y: centeredY))
                        }
                    }
                }
            } else if !scrollToHighlight {
                scrollView?.contentView.scroll(to: savedScroll)
                scrollView?.reflectScrolledClipView(scrollView!.contentView)
            }
        }
    }
}

private struct UncheckedAttributedBox: @unchecked Sendable {
    let value: NSAttributedString
}

private final class HighlightableCodeTextView: NSTextView {
    var highlightedLineNumber: Int? {
        didSet { needsDisplay = true }
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let target = highlightedLineNumber, target > 0,
              let gutter = enclosingScrollView?.verticalRulerView as? LineNumberGutterView,
              let charRange = gutter.characterRange(forLine: target),
              let lm = layoutManager,
              let tc = textContainer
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

/// Fast `NSRulerView` drawing monospaced line numbers locked to `NSTextView` at 120fps.
private final class LineNumberGutterView: NSRulerView {
    private weak var textView: NSTextView?
    private var lineStarts: [Int] = [0]
    var isDark: Bool = true
    var highlightLine: Int?
    var fontSize: CGFloat = 13

    init(scrollView: NSScrollView, textView: NSTextView) {
        self.textView = textView
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        self.clientView = textView
        self.ruleThickness = 46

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
    required init(coder: NSCoder) { fatalError() }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func invalidateGutter() {
        needsDisplay = true
    }

    func rebuildLineStarts(for text: String) {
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
        let digits = max(3, String(starts.count).count)
        let neededThickness = CGFloat(digits) * 8.5 + 18
        if abs(ruleThickness - neededThickness) >= 2 {
            ruleThickness = neededThickness
        }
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

    override func drawHashMarksAndLabels(in rect: NSRect) {
        let bg = isDark
            ? NSColor(srgbRed: 0x15 / 255.0, green: 0x17 / 255.0, blue: 0x1B / 255.0, alpha: 1)
            : NSColor(srgbRed: 0xF5 / 255.0, green: 0xF5 / 255.0, blue: 0xF4 / 255.0, alpha: 1)
        bg.setFill()
        rect.fill()

        // Hairline separator on trailing edge
        NSColor.separatorColor.withAlphaComponent(0.35).setFill()
        NSRect(x: bounds.maxX - 0.5, y: rect.minY, width: 0.5, height: rect.height).fill()

        guard let textView,
              let lm = textView.layoutManager,
              let tc = textView.textContainer
        else { return }

        let visibleRect = scrollView?.documentVisibleRect ?? textView.visibleRect
        let glyphRange = lm.glyphRange(forBoundingRect: visibleRect, in: tc)
        let charRange = lm.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)

        let gutterFont = NSFont.monospacedDigitSystemFont(ofSize: max(10, fontSize - 1.5), weight: .regular)
        let normalColor = NSColor.secondaryLabelColor.withAlphaComponent(0.65)
        let accentColor = NSColor.controlAccentColor
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .right

        let startLine = lineNumber(forCharIndex: charRange.location)
        let endChar = NSMaxRange(charRange)
        let insetY = textView.textContainerInset.height

        var idx = startLine - 1
        while idx < lineStarts.count {
            let lineCharStart = lineStarts[idx]
            if lineCharStart > endChar && idx > startLine - 1 { break }

            let glyphIndex = lm.glyphIndexForCharacter(at: min(lineCharStart, max(0, lm.numberOfGlyphs - 1)))
            guard glyphIndex < lm.numberOfGlyphs else { break }

            var effectiveRange = NSRange(location: 0, length: 0)
            let lineFragment = lm.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: &effectiveRange, withoutAdditionalLayout: true)
            let y = lineFragment.minY + insetY - visibleRect.minY

            if y + lineFragment.height >= rect.minY && y <= rect.maxY {
                let lineNum = idx + 1
                let isHighlighted = (lineNum == highlightLine)
                if isHighlighted {
                    NSColor.controlAccentColor.withAlphaComponent(0.15).setFill()
                    NSRect(x: 0, y: y, width: ruleThickness, height: lineFragment.height).fill()
                }
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: gutterFont,
                    .foregroundColor: isHighlighted ? accentColor : normalColor,
                    .paragraphStyle: paragraph,
                ]
                let label = "\(lineNum)" as NSString
                let drawRect = NSRect(x: 4, y: y + 1, width: ruleThickness - 12, height: lineFragment.height)
                label.draw(in: drawRect, withAttributes: attrs)
            }
            idx += 1
        }
    }
}
#else
private struct IOSCodeTextView: View {
    let text: String
    let fileExtension: String
    let highlightLine: Int?
    let fontSize: CGFloat
    let isDark: Bool

    var body: some View {
        let lines = text.components(separatedBy: "\n")
        ScrollViewReader { proxy in
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { idx, line in
                        let lineNumber = idx + 1
                        HStack(alignment: .top, spacing: 10) {
                            Text("\(lineNumber)")
                                .font(.system(size: max(10, fontSize - 1), design: .monospaced))
                                .foregroundStyle(.secondary)
                                .frame(width: 40, alignment: .trailing)
                            Text(SyntaxHighlighter.highlightBlock(line, language: fileExtension, isDark: isDark, fontSize: fontSize))
                                .font(.system(size: fontSize, design: .monospaced))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 1)
                        .background(highlightLine == lineNumber ? Color.accentColor.opacity(0.2) : Color.clear)
                        .id(lineNumber)
                    }
                }
                .textSelection(.enabled)
                .padding(.vertical, 8)
            }
            .onAppear {
                if let target = highlightLine {
                    proxy.scrollTo(target, anchor: .center)
                }
            }
        }
    }
}
#endif
