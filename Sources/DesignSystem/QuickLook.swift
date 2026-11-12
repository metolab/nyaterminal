import SwiftUI
#if !os(macOS)
import QuickLook
#endif

public extension View {
    /// The system's Quick Look for a local file on iOS, shown while `url` holds one, and `url` cleared when a person closes it, by
    /// `quickLookPreview`, which presents and dismisses its controller by itself. Nothing on a Mac: the shared panel answers to a list
    /// in the responder chain, which drives it, as the Finder's does (`FileTableView` in `FeatureFiles`).
    func nyaQuickLook(_ url: Binding<URL?>) -> some View {
        #if os(macOS)
        self
        #else
        quickLookPreview(url)
        #endif
    }
}
