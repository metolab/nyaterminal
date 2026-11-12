import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Where controls are in their window, for a scripted run to press them where a person would. SwiftUI builds its accessibility tree
/// only for an accessibility client, so a run in the app cannot find a control that way. Controls that want to be found report their
/// frame here in the window's own coordinates, as AppKit has them, from wherever they are hosted, a toolbar included; with no recorder
/// in the environment, which is every Release build, nothing is done.
@MainActor
public final class FrameRecorder {
    #if os(macOS)
    private struct Entry {
        weak var view: NSView?
    }

    /// Every view that reported a name, since SwiftUI can make a view's replacement before the old one goes, and the old one's last
    /// update came after the new one's first: the one asked for is the one still in a window.
    private var views: [String: [Entry]] = [:]

    /// A view of AppKit's own can report itself, as a table's cells do.
    public func register(_ identifier: String, _ view: NSView) {
        var entries = views[identifier, default: []].filter { $0.view != nil && $0.view !== view }
        entries.append(Entry(view: view))
        views[identifier] = entries
    }

    /// A view reused for something else, which no longer shows what it reported.
    public func unregister(_ identifier: String, _ view: NSView) {
        views[identifier] = views[identifier]?.filter { $0.view != nil && $0.view !== view }
    }

    /// Asked now, so that a control that went away is not there and one that moved is where it is.
    public var frames: [String: CGRect] {
        views.compactMapValues { entries in
            let view = entries.reversed().compactMap(\.view).first {
                $0.window != nil && !$0.isHiddenOrHasHiddenAncestor
            }
            return view.map { $0.convert($0.bounds, to: nil) }
        }
    }

    /// The number of the window the view reported as `identifier` is in, for a press there.
    public func windowNumber(of identifier: String) -> Int? {
        views[identifier]?.reversed().compactMap(\.view?.window).first?.windowNumber
    }
    #else
    public var frames: [String: CGRect] { [:] }
    public func windowNumber(of identifier: String) -> Int? { nil }
    #endif

    public init() {}
}

public extension EnvironmentValues {
    @Entry var nyaFrameRecorder: FrameRecorder?
}

public extension View {
    /// Reports this view's frame under `identifier`, when a recorder is in the environment.
    func nyaRecordsFrame(_ identifier: String) -> some View {
        modifier(RecordsFrame(identifier: identifier))
    }
}

private struct RecordsFrame: ViewModifier {
    let identifier: String
    @Environment(\.nyaFrameRecorder) private var recorder

    func body(content: Content) -> some View {
        #if os(macOS)
        if let recorder {
            content.background { FrameReporter(identifier: identifier, recorder: recorder) }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

#if os(macOS)
private struct FrameReporter: NSViewRepresentable {
    let identifier: String
    let recorder: FrameRecorder

    func makeNSView(context: Context) -> ReporterView {
        let view = ReporterView()
        recorder.register(identifier, view)
        return view
    }

    func updateNSView(_ view: ReporterView, context: Context) {
        recorder.register(identifier, view)
    }

    /// Measures, and takes nothing: a view of AppKit's behind a control is what AppKit's hit test finds first, and one that answered
    /// it took every press on the control.
    final class ReporterView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
#endif
