import Foundation
import SwiftUI

/// Every window's phase, since there can be several: iPad windows side by side, or one in the background with another in front.
/// What one window does says nothing of the others. Streams stay while any window can be seen, and the app counts as in the background
/// only when every window is.
struct SceneActivity {
    private var phases: [UUID: ScenePhase] = [:]
    /// Windows whose detail has a sheet over it: Settings, or the Files sheet on a phone.
    private var covered: Set<UUID> = []

    /// `nil` when the window is gone.
    mutating func set(_ scene: UUID, _ phase: ScenePhase?) {
        phases[scene] = phase
        if phase == nil { covered.remove(scene) }
    }

    mutating func set(_ scene: UUID, covered isCovered: Bool) {
        if isCovered { covered.insert(scene) } else { covered.remove(scene) }
    }

    /// Some window is on screen, in front or not. `.inactive` is a Mac window without focus, or a system sheet over one.
    var anyVisible: Bool { phases.values.contains { $0 != .background } }
    /// Some window is in front and its detail can be seen: on a Mac the app is active, on iOS a scene is in the foreground, and no
    /// sheet is over it.
    var anyDetailInFront: Bool { phases.contains { $0.value == .active && !covered.contains($0.key) } }
    var allInBackground: Bool { !phases.isEmpty && phases.values.allSatisfy { $0 == .background } }
}
