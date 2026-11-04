import Foundation
import Security

/// What this process was signed with.
public enum CodeSignature {
    /// Whether the running app carries `entitlement`. A Mac build from the check scripts is unsigned, and CloudKit stops a process
    /// that uses it without the entitlement, so this is asked first. iOS cannot ask, and every iOS build that runs is signed with what
    /// `project.yml` declares, ad hoc on the simulator included, so the answer there is yes.
    public static func has(_ entitlement: String) -> Bool {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        return SecTaskCopyValueForEntitlement(task, entitlement as CFString, nil) != nil
        #else
        return true
        #endif
    }
}
