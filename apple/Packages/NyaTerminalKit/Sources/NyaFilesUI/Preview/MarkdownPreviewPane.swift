import NyaCore
import SwiftUI

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Pure-Swift native GFM Markdown renderer (<2ms parse, zero WebKit process overhead).
/// Supports headings, syntax-highlighted fenced code blocks (with Copy button), GFM tables,
/// callout blockquotes (`[!NOTE]`/`[!TIP]`/`[!WARNING]`/`[!IMPORTANT]`/`[!CAUTION]`),
/// nested & task lists, horizontal rules, clickable web & relative file links, and relative remote/local images!
struct MarkdownPreviewPane: View {
    let markdown: String
    let nodeId: String
    let documentDirectory: String
    let materializer: FileMaterializer
    let clipboardService: FileClipboardService
    let codeFontSize: CGFloat
    let onOpenRelativeLink: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    @State private var document: MarkdownDocument

    init(
        markdown: String,
        nodeId: String,
        documentDirectory: String,
        materializer: FileMaterializer,
        clipboardService: FileClipboardService,
        codeFontSize: CGFloat = 13,
        onOpenRelativeLink: @escaping (String) -> Void
    ) {
        self.markdown = markdown
        self.nodeId = nodeId
        self.documentDirectory = documentDirectory
        self.materializer = materializer
        self.clipboardService = clipboardService
        self.codeFontSize = codeFontSize
        self.onOpenRelativeLink = onOpenRelativeLink
        // Parse normal-sized Markdown (< 128 KB) synchronously in <1ms for zero initial blank flash.
        if markdown.utf8.count < 128_000 {
            self._document = State(initialValue: MarkdownParser.parse(markdown))
        } else {
            self._document = State(initialValue: MarkdownDocument(blocks: []))
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(Array(document.blocks.enumerated()), id: \.offset) { _, block in
                    renderBlock(block)
                }
            }
            .textSelection(.enabled)
            #if os(iOS)
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            #else
            .padding(.horizontal, 28)
            .padding(.vertical, 22)
            #endif
            .frame(maxWidth: 860, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .scrollContentBackground(.hidden)
        .environment(\.openURL, OpenURLAction { url in
            if let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" || scheme == "mailto" {
                openURL(url)
                return .handled
            }
            let raw = url.isFileURL ? url.path : url.absoluteString
            if !raw.isEmpty {
                let resolved = resolveRelativePath(raw)
                onOpenRelativeLink(resolved)
                return .handled
            }
            return .systemAction
        })
        .task(id: markdown) {
            if markdown.utf8.count < 128_000 {
                document = MarkdownParser.parse(markdown)
                return
            }
            let src = markdown
            let parsed = await Task.detached(priority: .userInitiated) {
                MarkdownParser.parse(src)
            }.value
            document = parsed
        }
    }

    @ViewBuilder
    private func renderBlock(_ block: MarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let text):
            VStack(alignment: .leading, spacing: 6) {
                inlineText(text)
                    .font(headingFont(level: level))
                    .foregroundStyle(level >= 5 ? .secondary : .primary)
                if level <= 2 {
                    Divider()
                }
            }
            .padding(.top, level == 1 ? 6 : 4)

        case .paragraph(let text):
            inlineText(text)
                .font(.system(size: 14))
                .foregroundStyle(.primary)
                .lineSpacing(4.5)
                .fixedSize(horizontal: false, vertical: true)

        case .codeBlock(let language, let code):
            MarkdownCodeCard(
                language: language,
                code: code,
                fontSize: codeFontSize,
                isDark: colorScheme == .dark,
                onCopy: { clipboardService.copyText(code) }
            )

        case .blockquote(let callout, let lines):
            let accent = calloutColor(callout)
            HStack(alignment: .top, spacing: 0) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(accent)
                    .frame(width: 3.5)
                VStack(alignment: .leading, spacing: 6) {
                    if let callout {
                        Label(callout.title, systemImage: calloutIcon(callout))
                            .font(.caption.weight(.bold))
                            .foregroundStyle(accent)
                    }
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, qLine in
                        inlineText(qLine)
                            .font(.system(size: 13.5))
                            .foregroundStyle(callout == nil ? .secondary : .primary)
                            .lineSpacing(3.5)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(accent.opacity(callout == nil ? 0.06 : 0.10))
            )

        case .list(let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(items) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        listMarker(item)
                            .frame(minWidth: 16, alignment: .trailing)
                        inlineText(item.text)
                            .font(.system(size: 14))
                            .foregroundStyle(.primary)
                            .lineSpacing(3.5)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, CGFloat(item.indentLevel) * 18)
                }
            }

        case .table(let headers, let alignments, let rows):
            MarkdownTableView(headers: headers, alignments: alignments, rows: rows)

        case .image(let alt, let source):
            MarkdownInlineImageView(
                alt: alt,
                source: source,
                nodeId: nodeId,
                documentDirectory: documentDirectory,
                materializer: materializer
            )

        case .thematicBreak:
            Divider()
                .padding(.vertical, 6)
        }
    }

    private func inlineText(_ raw: String) -> Text {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        if var attr = try? AttributedString(markdown: raw, options: options) {
            for run in attr.runs {
                if run.inlinePresentationIntent?.contains(.code) == true {
                    attr[run.range].font = .system(size: codeFontSize, design: .monospaced)
                    attr[run.range].backgroundColor = Color.primary.opacity(0.08)
                }
            }
            return Text(attr)
        }
        return Text(raw)
    }

    private func headingFont(level: Int) -> Font {
        switch level {
        case 1: return .system(size: 26, weight: .bold)
        case 2: return .system(size: 21, weight: .semibold)
        case 3: return .system(size: 17.5, weight: .semibold)
        case 4: return .system(size: 15.5, weight: .semibold)
        case 5: return .system(size: 14, weight: .semibold)
        default: return .system(size: 13, weight: .semibold)
        }
    }

    @ViewBuilder
    private func listMarker(_ item: MarkdownListItem) -> some View {
        if let checked = item.checked {
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .font(.system(size: 13))
                .foregroundStyle(checked ? Color.accentColor : Color.secondary)
        } else if let ordinal = item.ordinal {
            Text("\(ordinal).")
                .font(.system(size: 13.5).monospacedDigit())
                .foregroundStyle(.secondary)
        } else {
            Text(item.indentLevel % 2 == 0 ? "•" : "◦")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(.secondary)
        }
    }

    private func calloutColor(_ kind: MarkdownCalloutKind?) -> Color {
        switch kind {
        case .note: return .blue
        case .tip: return .green
        case .important: return .purple
        case .warning: return .orange
        case .caution: return .red
        case nil: return .secondary
        }
    }

    private func calloutIcon(_ kind: MarkdownCalloutKind) -> String {
        switch kind {
        case .note: return "info.circle.fill"
        case .tip: return "lightbulb.fill"
        case .important: return "exclamationmark.bubble.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .caution: return "octagon.fill"
        }
    }

    private func resolveRelativePath(_ raw: String) -> String {
        if raw.hasPrefix("/") || raw.hasPrefix("~") {
            return raw
        }
        let cleaned = raw.split(separator: "#").first.map(String.init) ?? raw
        return URL(fileURLWithPath: documentDirectory).appendingPathComponent(cleaned).standardized.path
    }
}

private struct MarkdownCodeCard: View {
    let language: String
    let code: String
    let fontSize: CGFloat
    let isDark: Bool
    let onCopy: () -> Void

    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.isEmpty ? "code" : language)
                    .font(.caption2.monospaced().weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    onCopy()
                    #if canImport(UIKit)
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    #endif
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                        copied = false
                    }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(copied ? .green : .secondary)
                        #if os(iOS)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        #endif
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.05))

            Divider()

            ScrollView(.horizontal, showsIndicators: true) {
                Text(SyntaxHighlighter.highlightBlock(code, language: language, isDark: isDark, fontSize: fontSize))
                    .font(.system(size: fontSize, design: .monospaced))
                    .lineSpacing(3)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollContentBackground(.hidden)
        }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isDark
                      ? Color(red: 0x15 / 255.0, green: 0x17 / 255.0, blue: 0x1B / 255.0)
                      : Color(red: 0xF4 / 255.0, green: 0xF4 / 255.0, blue: 0xF2 / 255.0))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(.separator.opacity(0.45), lineWidth: 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

private struct MarkdownTableView: View {
    let headers: [String]
    let alignments: [MarkdownTableAlignment]
    let rows: [[String]]

    private func swiftAlignment(_ index: Int) -> Alignment {
        guard alignments.indices.contains(index) else { return .leading }
        switch alignments[index] {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(Array(headers.enumerated()), id: \.offset) { col, title in
                        cellText(title, bold: true)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(minWidth: 96, maxWidth: 280, alignment: swiftAlignment(col))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color.primary.opacity(0.07))
                    }
                }
                Divider()
                ForEach(Array(rows.enumerated()), id: \.offset) { rowIdx, row in
                    GridRow {
                        ForEach(0..<headers.count, id: \.self) { col in
                            let val = col < row.count ? row[col] : ""
                            cellText(val, bold: false)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(minWidth: 96, maxWidth: 280, alignment: swiftAlignment(col))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(rowIdx % 2 == 1 ? Color.primary.opacity(0.035) : Color.clear)
                        }
                    }
                    if rowIdx < rows.count - 1 {
                        Divider().opacity(0.45)
                    }
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(.separator.opacity(0.5), lineWidth: 0.5)
            )
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .scrollContentBackground(.hidden)
    }

    private func cellText(_ raw: String, bold: Bool) -> Text {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        if var attr = try? AttributedString(markdown: raw, options: options) {
            for run in attr.runs {
                if run.inlinePresentationIntent?.contains(.code) == true {
                    attr[run.range].font = .system(size: 12, design: .monospaced)
                    attr[run.range].backgroundColor = Color.primary.opacity(0.08)
                }
            }
            return Text(attr)
                .font(.system(size: 13, weight: bold ? .semibold : .regular))
        }
        return Text(raw)
            .font(.system(size: 13, weight: bold ? .semibold : .regular))
    }
}

private struct MarkdownInlineImageView: View {
    let alt: String
    let source: String
    let nodeId: String
    let documentDirectory: String
    let materializer: FileMaterializer

    @State private var loadedLocalURL: URL?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let remoteURL = URL(string: source),
               let scheme = remoteURL.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                AsyncImage(url: remoteURL) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .scaledToFit()
                            .frame(maxHeight: 420)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    case .failure:
                        brokenImagePill
                    default:
                        ProgressView().controlSize(.small).frame(height: 60)
                    }
                }
            } else if let loadedLocalURL {
                #if canImport(AppKit)
                if let img = NSImage(contentsOf: loadedLocalURL) {
                    Image(nsImage: img)
                        .resizable()
                        .scaledToFit()
                        .frame(maxHeight: 420)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                } else {
                    brokenImagePill
                }
                #elseif canImport(UIKit)
                if let img = UIImage(contentsOfFile: loadedLocalURL.path) {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFit()
                        .frame(maxHeight: 420)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                } else {
                    brokenImagePill
                }
                #endif
            } else if failed {
                brokenImagePill
            } else {
                ProgressView().controlSize(.small).frame(height: 44)
            }

            if !alt.isEmpty {
                Text(alt)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: source) {
            let lower = source.lowercased()
            guard !lower.hasPrefix("http://") && !lower.hasPrefix("https://") else { return }
            let resolvedPath: String
            if source.hasPrefix("/") {
                resolvedPath = source
            } else {
                resolvedPath = URL(fileURLWithPath: documentDirectory).appendingPathComponent(source).standardized.path
            }
            let ref = FileTransferRef(
                nodeId: nodeId,
                path: resolvedPath,
                name: URL(fileURLWithPath: resolvedPath).lastPathComponent,
                isDirectory: false
            )
            do {
                loadedLocalURL = try await materializer.materialize(ref, trackTransfer: false)
            } catch {
                failed = true
            }
        }
    }

    private var brokenImagePill: some View {
        HStack(spacing: 6) {
            Image(systemName: "photo")
                .foregroundStyle(.secondary)
            Text(alt.isEmpty ? source : "\(alt) (\(source))")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
    }
}
