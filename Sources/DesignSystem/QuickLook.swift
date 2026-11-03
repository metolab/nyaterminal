import SwiftUI
#if os(macOS)
import AppKit
import Quartz
#else
import QuickLook
#endif

public extension View {
    /// The system's Quick Look for a local file, shown while `url` holds one, and `url` cleared when a person closes it. On a Mac the
    /// shared panel, driven directly: SwiftUI's `quickLookPreview` left it up when the app cleared the binding, so Space could not close
    /// it again. On iOS, `quickLookPreview`, which presents and dismisses its controller by itself.
    func nyaQuickLook(_ url: Binding<URL?>) -> some View {
        #if os(macOS)
        modifier(MacQuickLook(url: url))
        #else
        quickLookPreview(url)
        #endif
    }
}

#if os(macOS)
private struct MacQuickLook: ViewModifier {
    @Binding var url: URL?
    @State private var panel = QuickLookPanelController()

    func body(content: Content) -> some View {
        content
            .onChange(of: url, initial: true) { _, new in
                if let new {
                    panel.show(new) { url = nil }
                } else {
                    panel.close()
                }
            }
            .onDisappear { panel.close() }
    }
}

/// One file in the shared panel. The panel answers to whoever set its data source last, and says when it closes.
@MainActor
final class QuickLookPanelController: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    private var url: URL?
    private var onClose: (() -> Void)?

    func show(_ url: URL, onClose: @escaping () -> Void) {
        self.url = url
        self.onClose = onClose
        let panel = QLPreviewPanel.shared()
        panel?.dataSource = self
        panel?.delegate = self
        panel?.reloadData()
        panel?.makeKeyAndOrderFront(nil)
    }

    func close() {
        guard url != nil else { return }
        url = nil
        onClose = nil
        // Not checked against the panel's data source: on taking the keyboard the panel asks the responder chain for a controller
        // again, which can change it. What this showed, it closes.
        guard QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared() else { return }
        panel.orderOut(nil)
        panel.close()
    }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { url == nil ? 0 : 1 }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated { url as NSURL? }
    }

    /// Closed in the panel, by Space, Escape or its button.
    nonisolated func windowWillClose(_ notification: Notification) {
        MainActor.assumeIsolated {
            let closed = onClose
            url = nil
            onClose = nil
            closed?()
        }
    }
}
#endif
