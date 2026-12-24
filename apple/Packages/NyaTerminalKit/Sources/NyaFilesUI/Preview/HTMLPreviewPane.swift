import NyaCore
import SwiftUI

/// Live rendered HTML Preview pane backed by `PreviewWebController` + directory-sandboxed `nya-fs://`.
/// Supports relative CSS, JS (ES modules & inline), images, SVGs, fonts, video/audio (HTTP 206 streaming),
/// external CDN resources, in-place multi-page HTML navigation, page zoom, and `⌘F` find.
struct HTMLPreviewPane: View {
    @Bindable var session: PreviewSession
    let item: PreviewItem

    @Environment(\.openURL) private var openURL

    var body: some View {
        PreviewWebViewHost(controller: session.webController, showProgressBar: true)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onAppear {
                let openExternal = openURL
                session.webController.onOpenExternalURL = { url in openExternal(url) }
                loadDocument(forceReload: false)
            }
            .onChange(of: item.id) { _, _ in
                loadDocument(forceReload: false)
            }
            .onChange(of: session.htmlJavaScriptEnabled) { _, enabled in
                session.webController.setHTMLJavaScriptEnabled(enabled)
            }
            .onChange(of: session.findTriggerToken) { _, token in
                if token > 0 {
                    session.webController.openFind()
                }
            }
            .onChange(of: session.webReloadToken) { _, token in
                if token > 0 {
                    loadDocument(forceReload: true)
                }
            }
    }

    private func loadDocument(forceReload: Bool) {
        session.webController.loadHTML(
            nodeId: item.nodeId,
            path: item.path,
            documentDirectory: item.parentDirectory,
            fileName: item.name,
            modifiedUnix: item.modifiedUnix,
            size: item.size,
            javaScriptEnabled: session.htmlJavaScriptEnabled,
            forceReload: forceReload
        )
    }
}
