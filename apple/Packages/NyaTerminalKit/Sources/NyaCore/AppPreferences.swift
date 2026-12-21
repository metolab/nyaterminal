import Foundation
import Observation
import SwiftUI

public enum OptionKeyPolicy: String, CaseIterable, Identifiable {
    case left
    case both
    case none

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .left: return "Left Option as Alt"
        case .both: return "Both Options as Alt"
        case .none: return "Normal Option Keys"
        }
    }

    public var ghosttyValue: String {
        switch self {
        case .left: return "left"
        case .both: return "true"
        case .none: return "false"
        }
    }
}

/// Policy controlling OSC 52 terminal clipboard read/write access in `libghostty`.
public enum ClipboardPolicy: String, CaseIterable, Identifiable {
    case allow
    case ask
    case deny

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .allow: return "Allow"
        case .ask: return "Ask Before Access"
        case .deny: return "Deny"
        }
    }

    public var ghosttyValue: String { rawValue }
}

/// Policy controlling remote-initiated browser open requests (`$BROWSER` -> `nyaterminald open`).
public enum RemoteOpenURLPolicy: String, CaseIterable, Identifiable {
    case ask
    case deny

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .ask: return "Ask Before Opening"
        case .deny: return "Deny"
        }
    }
}

public enum SidebarDetailMode: String, CaseIterable, Identifiable {
    case agent
    case cwd
    case process
    case none

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .agent: return "Agent Activity (Default)"
        case .cwd: return "Working Directory"
        case .process: return "Running Process"
        case .none: return "Hidden"
        }
    }
}

public enum AppearanceMode: String, CaseIterable, Identifiable {
    case system
    case dark
    case light

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .system: return "System"
        case .dark: return "Dark"
        case .light: return "Light"
        }
    }

    public var swiftUIScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .dark: return .dark
        case .light: return .light
        }
    }
}

@MainActor
@Observable
public final class AppPreferences {
    #if os(iOS)
    public static let defaultFontSize: Float = 11
    #else
    public static let defaultFontSize: Float = 14
    #endif
    public static let fontSizeRange: ClosedRange<Float> = 7...36
    public static let defaultFontFamily: String = "JetBrains Mono"
    public static let defaultCJKFontFamily: String = "PingFang SC"

    /// Fixed primary monospace font family (`JetBrains Mono`).
    public var fontFamily: String { Self.defaultFontFamily }
    /// Fixed CJK fallback font family (`PingFang SC`).
    public var cjkFontFamily: String { Self.defaultCJKFontFamily }
    public var fontSize: Float {
        didSet { save(fontSize, key: "fontSize") }
    }
    public var optionKey: OptionKeyPolicy {
        didSet { save(optionKey.rawValue, key: "optionKey") }
    }
    public var copyOnSelect: Bool {
        didSet { save(copyOnSelect, key: "copyOnSelect") }
    }
    public var clipboardRead: ClipboardPolicy {
        didSet { save(clipboardRead.rawValue, key: "clipboardRead") }
    }
    public var clipboardWrite: ClipboardPolicy {
        didSet { save(clipboardWrite.rawValue, key: "clipboardWrite") }
    }
    public var remoteOpenURL: RemoteOpenURLPolicy {
        didSet { save(remoteOpenURL.rawValue, key: "remoteOpenURL") }
    }
    public var appearance: AppearanceMode {
        didSet { save(appearance.rawValue, key: "appearance") }
    }

    public var sidebarDetail: SidebarDetailMode {
        didSet { save(sidebarDetail.rawValue, key: "sidebarDetail") }
    }
    public var showCarrierPill: Bool {
        didSet { save(showCarrierPill, key: "showCarrierPill") }
    }
    public var showHiddenFiles: Bool {
        didSet { save(showHiddenFiles, key: "showHiddenFiles") }
    }
    public var showIOSComposeBar: Bool {
        didSet { save(showIOSComposeBar, key: "showIOSComposeBar") }
    }

    public var notificationsEnabled: Bool {
        didSet { save(notificationsEnabled, key: "notificationsEnabled") }
    }
    public var notifyOnDone: Bool {
        didSet { save(notifyOnDone, key: "notifyOnDone") }
    }
    public var notifyOnWaiting: Bool {
        didSet { save(notifyOnWaiting, key: "notifyOnWaiting") }
    }
    public var notifyOnError: Bool {
        didSet { save(notifyOnError, key: "notifyOnError") }
    }
    public var notificationSound: Bool {
        didSet { save(notificationSound, key: "notificationSound") }
    }

    /// Monotonic counter incremented whenever terminal visual/input prefs change.
    public var revision: Int = 0

    private let defaults = UserDefaults.standard
    private let prefix = "nyaterminal.v2.pref."

    public init() {
        let d = UserDefaults.standard
        let p = "nyaterminal.v2.pref."

        let sz = d.float(forKey: p + "fontSize")
        self.fontSize = sz > 0 ? min(max(sz, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound) : Self.defaultFontSize
        self.optionKey = d.string(forKey: p + "optionKey").flatMap(OptionKeyPolicy.init(rawValue:)) ?? .left
        self.copyOnSelect = d.object(forKey: p + "copyOnSelect") as? Bool ?? true
        self.clipboardRead = d.string(forKey: p + "clipboardRead").flatMap(ClipboardPolicy.init(rawValue:)) ?? .ask
        self.clipboardWrite = d.string(forKey: p + "clipboardWrite").flatMap(ClipboardPolicy.init(rawValue:)) ?? .allow
        self.remoteOpenURL = d.string(forKey: p + "remoteOpenURL").flatMap(RemoteOpenURLPolicy.init(rawValue:)) ?? .ask
        self.appearance = d.string(forKey: p + "appearance").flatMap(AppearanceMode.init(rawValue:)) ?? .system
        self.sidebarDetail = d.string(forKey: p + "sidebarDetail").flatMap(SidebarDetailMode.init(rawValue:)) ?? .agent
        self.showCarrierPill = d.object(forKey: p + "showCarrierPill") as? Bool ?? true
        self.showHiddenFiles = d.object(forKey: p + "showHiddenFiles") as? Bool ?? false
        self.showIOSComposeBar = d.object(forKey: p + "showIOSComposeBar") as? Bool ?? true
        self.notificationsEnabled = d.object(forKey: p + "notificationsEnabled") as? Bool ?? true
        self.notifyOnDone = d.object(forKey: p + "notifyOnDone") as? Bool ?? true
        self.notifyOnWaiting = d.object(forKey: p + "notifyOnWaiting") as? Bool ?? true
        self.notifyOnError = d.object(forKey: p + "notifyOnError") as? Bool ?? true
        self.notificationSound = d.object(forKey: p + "notificationSound") as? Bool ?? true
    }

    public func changeFontSize(by delta: Float) {
        let next = min(max((fontSize + delta).rounded(), Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound)
        if next != fontSize {
            fontSize = next
        }
    }

    public func resetFontSize() {
        fontSize = Self.defaultFontSize
    }

    private func save(_ value: Any, key: String) {
        defaults.set(value, forKey: prefix + key)
        if ["fontSize", "optionKey", "copyOnSelect", "clipboardRead", "clipboardWrite", "appearance"].contains(key) {
            revision += 1
        }
    }
}
