import NyaCore
import SwiftUI

/// Full-featured Offline Markdown Preview pane powered by the unified `PreviewWebController`:
/// - CommonMark + GFM (tables, task lists, footnotes, GitHub `[!NOTE]`/`[!WARNING]` callouts, `<details>`)
/// - Full multimedia: inline & HTML `<img>`, SVG vectors, animated GIF/WebP, `<picture>` dark/light sets,
///   `<video>` / `<audio>` (plus `![caption](./demo.mp4)` syntax sugar) with HTTP 206 remote streaming
/// - Offline KaTeX math (`$...$`, `$$...$$`, ` ```math `)
/// - Lazy-loaded offline Mermaid v11 diagrams with live theme sync, pan/zoom lightbox, source toggle, & error fallback
/// - Native `⌘F` find, `⌘±/0` zoom, code Copy buttons, relative file navigation, and clickable image lightbox.
struct MarkdownPreviewPane: View {
    @Bindable var session: PreviewSession
    let content: TextPreviewContent
    let item: PreviewItem
    let onLoadFull: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL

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

            PreviewWebViewHost(controller: session.webController)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            let openExternal = openURL
            session.webController.onOpenExternalURL = { url in openExternal(url) }
            renderCurrent()
        }
        .onChange(of: content.contentID) { _, _ in
            renderCurrent()
        }
        .onChange(of: item.id) { _, _ in
            renderCurrent()
        }
        .onChange(of: colorScheme) { _, next in
            session.webController.updateMarkdownAppearance(
                isDark: next == .dark,
                fontSize: session.codeFontSize,
                fontFamily: session.preferences.fontFamily
            )
        }
        .onChange(of: session.codeFontSize) { _, nextSize in
            session.webController.updateMarkdownAppearance(
                isDark: colorScheme == .dark,
                fontSize: nextSize,
                fontFamily: session.preferences.fontFamily
            )
        }
        .onChange(of: session.preferences.fontFamily) { _, nextFamily in
            session.webController.updateMarkdownAppearance(
                isDark: colorScheme == .dark,
                fontSize: session.codeFontSize,
                fontFamily: nextFamily
            )
        }
        .onChange(of: session.findTriggerToken) { _, token in
            if token > 0 {
                session.webController.openFind()
            }
        }
        .onChange(of: session.webReloadToken) { _, token in
            if token > 0 {
                renderCurrent(forceReload: true)
            }
        }
    }

    private func renderCurrent(forceReload: Bool = false) {
        session.webController.renderMarkdown(
            markdown: content.text,
            nodeId: item.nodeId,
            path: item.path,
            documentDirectory: item.parentDirectory,
            isDark: colorScheme == .dark,
            fontSize: session.codeFontSize,
            fontFamily: session.preferences.fontFamily,
            forceReload: forceReload
        )
    }
}
