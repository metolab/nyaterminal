import Foundation
import SwiftUI

/// Every window's phase, since there can be several: iPad windows side by side, or one in the background with another in front.
/// What one window does says nothing of the others. Streams stay while any window can be seen, and the app counts as in the background
/// only when every window is.
struct SceneActivity {
    private var phases: [UUID: ScenePhase] = [:]

    /// `nil` when the window is gone.
    mutating func set(_ scene: UUID, _ phase: ScenePhase?) {
        phases[scene] = phase
    }

    /// Some window is on screen, in front or not. `.inactive` is a Mac window without focus, or a system sheet over one.
    var anyVisible: Bool { phases.values.contains { $0 != .background } }
    var allInBackground: Bool { !phases.isEmpty && phases.values.allSatisfy { $0 == .background } }
}
