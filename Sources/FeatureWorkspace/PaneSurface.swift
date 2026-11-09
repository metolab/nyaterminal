import Domain
import MachineRuntime
import SwiftUI

/// Everything a view that shows a pane's terminal gets to know.
public struct PaneSurfaceContext: Hashable, Sendable {
    public let machine: MachineID
    public let pane: Pane
    /// The pane the keyboard belongs to in its tab.
    public let isSelected: Bool
    /// False while the machine is not online: show the last frame, and do not send input.
    public let isLive: Bool
    /// Shown in its tab's layout, beside the others, rather than alone on a screen of its own.
    public let showsWholeTab: Bool

    public init(machine: MachineID, pane: Pane, isSelected: Bool, isLive: Bool, showsWholeTab: Bool) {
        self.machine = machine
        self.pane = pane
        self.isSelected = isSelected
        self.isLive = isLive
        self.showsWholeTab = showsWholeTab
    }
}

/// How a pane's content gets drawn. **This is the seam for terminals**: `AppComposition` chooses what goes
/// here, and `FeatureWorkspace` only places it. A pane's identity is stable for as long as it stays in the
/// tab, so a view that holds a stream keeps it when the layout changes.
public struct PaneSurfaceBuilder {
    private let build: @MainActor (PaneSurfaceContext) -> AnyView
    private let buildComposer: (@MainActor (PaneSurfaceContext, String?) -> AnyView)?

    public init(_ build: @escaping @MainActor (PaneSurfaceContext) -> some View) {
        self.build = { AnyView(build($0)) }
        buildComposer = nil
    }

    /// - Parameter composer: the input box for a pane, under its terminal. The text is the pane's name where the box sits under a
    ///   tab of several panes and should say which it sends to.
    public init(
        _ build: @escaping @MainActor (PaneSurfaceContext) -> some View,
        composer: @escaping @MainActor (PaneSurfaceContext, String?) -> some View
    ) {
        self.build = { AnyView(build($0)) }
        buildComposer = { AnyView(composer($0, $1)) }
    }

    @MainActor
    func view(for context: PaneSurfaceContext) -> AnyView {
        build(context)
    }

    /// The input box, or `nil` where panes have none: a Mac.
    @MainActor
    func composer(for context: PaneSurfaceContext, target: String? = nil) -> AnyView? {
        buildComposer?(context, target)
    }
}
