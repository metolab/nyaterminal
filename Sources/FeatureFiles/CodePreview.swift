import DesignSystem
import SwiftUI

/// Text as code: a line number beside each line and the language's colours, by the file's name. Long lines wrap on a phone, where
/// scrolling sideways through every line is no way to read, and run on to the side on a wider screen; the preview's menu changes it.
/// A line asked for, from a path followed in a terminal, is marked and scrolled to the middle.
struct CodePreview: View {
    let text: String
    let fileName: String
    let isCut: Bool
    let wraps: Bool
    let line: Int?
    @State private var lines: [SyntaxHighlighter.Line]?
    /// Where lines run on to the side, how wide the widest is, so that every row is that wide. A lazy stack in a scroll view that goes
    /// both ways has no width of its own, and rows of their own widths slid about as it laid them out.
    @State private var rowWidth: CGFloat = 0

    /// Colouring is one pass, off the main thread; past this much text the lines are shown plain.
    nonisolated static let colourLimit = 512 * 1024

    var body: some View {
        Group {
            if let lines {
                content(lines)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: text.utf8.count) { lines = await Self.highlight(text, fileName: fileName) }
    }

    private nonisolated static func highlight(_ text: String, fileName: String) async -> [SyntaxHighlighter.Line] {
        await Task.detached(priority: .userInitiated) {
            let highlighter = SyntaxHighlighter(fileName: text.utf8.count <= colourLimit ? fileName : "")
            return highlighter.highlight(text)
        }.value
    }

    private func content(_ lines: [SyntaxHighlighter.Line]) -> some View {
        let digits = String(lines.count).count
        // Past the end of text that was cut, the last line there is.
        let marked = line.map { min(max($0, 1), lines.count) - 1 }
        return ScrollViewReader { proxy in
            // Rows at least as wide as what can be seen, so that the marked one is marked across it.
            GeometryReader { geometry in
                let width = max(rowWidth, geometry.size.width - Spacing.large)
                ScrollView(wraps ? .vertical : [.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        if isCut {
                            InlineNotice(severity: .info, title: L10n.text("files.preview.cut"))
                                .padding(.bottom, Spacing.medium)
                        }
                        ForEach(lines.indices, id: \.self) { index in
                            CodeLine(number: index + 1, digits: digits, segments: lines[index], wraps: wraps)
                                .frame(width: wraps ? nil : width, alignment: .leading)
                                .background(index == marked ? CodePalette.markedLine : .clear)
                        }
                    }
                    .padding(.vertical, Spacing.medium)
                    .padding(.trailing, Spacing.large)
                    .background(alignment: .topLeading) { if !wraps { widest(lines, digits: digits) } }
                }
            }
            .onAppear {
                guard let marked else { return }
                Task { @MainActor in proxy.scrollTo(marked, anchor: .leading) }
            }
        }
        // Rows measured for one way are not laid out again for the other.
        .id(wraps)
        .defaultScrollAnchor(.topLeading)
        .textSelection(.enabled)
        // One element, as the text was before it had lines: a screen reader reads it through, and tests find it by its words.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: String(text.prefix(4000))))
        .accessibilityIdentifier("files.preview.text")
    }

    /// The longest line by its characters, laid out hidden for its width. In a monospaced font that is the widest, but for wide
    /// characters, which are rare in code.
    private func widest(_ lines: [SyntaxHighlighter.Line], digits: Int) -> some View {
        let longest = lines.max { $0.reduce(0) { $0 + $1.text.count } < $1.reduce(0) { $0 + $1.text.count } } ?? []
        return CodeLine(number: 0, digits: digits, segments: longest, wraps: false)
            .hidden()
            .background {
                GeometryReader { proxy in
                    Color.clear.onAppear { rowWidth = proxy.size.width }
                        .onChange(of: proxy.size.width) { _, width in rowWidth = width }
                }
            }
            .accessibilityHidden(true)
    }
}

/// One line: its number in a gutter as wide as the last line's number, and its text.
private struct CodeLine: View {
    let number: Int
    let digits: Int
    let segments: SyntaxHighlighter.Line
    let wraps: Bool

    static let font = Font.system(.footnote, design: .monospaced)

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.medium + Spacing.small) {
            // As wide as the widest number, whatever the type size: the widest digits, hidden, under it.
            ZStack(alignment: .trailing) {
                Text(verbatim: String(repeating: "8", count: digits)).hidden()
                Text(verbatim: String(number)).foregroundStyle(CodePalette.gutter)
            }
            .font(Self.font)
            .monospacedDigit()
            .padding(.leading, Spacing.medium)
            .accessibilityHidden(true)
            Text(attributed)
                .font(Self.font)
                .fixedSize(horizontal: !wraps, vertical: true)
                .frame(maxWidth: wraps ? .infinity : nil, alignment: .leading)
        }
    }

    private var attributed: AttributedString {
        // An empty line would have no height.
        guard !segments.isEmpty else { return AttributedString(" ") }
        var result = AttributedString()
        for segment in segments {
            var run = AttributedString(segment.text)
            if let kind = segment.kind { run.foregroundColor = Self.colour(kind) }
            result.append(run)
        }
        return result
    }

    private static func colour(_ kind: SyntaxHighlighter.Kind) -> Color {
        switch kind {
        case .keyword, .tag: CodePalette.keyword
        case .string: CodePalette.string
        case .number: CodePalette.number
        case .comment: CodePalette.comment
        case .type: CodePalette.type
        case .attribute: CodePalette.attribute
        }
    }
}

/// An image to look at closely: pinch or double tap to zoom, drag to move about once zoomed.
struct ZoomableImage: View {
    let image: CGImage
    @State private var scale: CGFloat = 1
    @State private var settledScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var settledOffset: CGSize = .zero

    var body: some View {
        Image(decorative: image, scale: 1)
            .resizable()
            .scaledToFit()
            .scaleEffect(scale)
            .offset(offset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .clipped()
            .gesture(magnify)
            // Only once zoomed: at its own size a drag is the sheet's, to close it.
            .gesture(drag, including: scale > 1 ? .all : .none)
            .onTapGesture(count: 2) {
                withAnimation(.snappy) {
                    if scale > 1 { reset() } else { (scale, settledScale) = (2.5, 2.5) }
                }
            }
            .accessibilityAddTraits(.isImage)
            .accessibilityIdentifier("files.preview.image")
    }

    private var magnify: some Gesture {
        MagnifyGesture()
            .onChanged { scale = min(max(settledScale * $0.magnification, 1), 8) }
            .onEnded { _ in
                settledScale = scale
                if scale <= 1 { withAnimation(.snappy) { reset() } }
            }
    }

    private var drag: some Gesture {
        DragGesture()
            .onChanged {
                offset = CGSize(
                    width: settledOffset.width + $0.translation.width,
                    height: settledOffset.height + $0.translation.height
                )
            }
            .onEnded { _ in settledOffset = offset }
    }

    private func reset() {
        (scale, settledScale) = (1, 1)
        (offset, settledOffset) = (.zero, .zero)
    }
}
