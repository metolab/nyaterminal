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

public enum SessionLaunchMode: String, CaseIterable, Identifiable, Sendable {
    case tui
    case nativeAgent

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .tui: return "Terminal (TUI)"
        case .nativeAgent: return "Native Agent"
        }
    }

    public var shortTitle: String {
        switch self {
        case .tui: return "TUI"
        case .nativeAgent: return "Native"
        }
    }

    public var systemImage: String {
        switch self {
        case .tui: return "terminal"
        case .nativeAgent: return "sparkles"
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
        didSet {
            guard fontSize != oldValue else { return }
            save(fontSize, key: "fontSize", bumpsTerminalRevision: true)
        }
    }
    public var optionKey: OptionKeyPolicy {
        didSet {
            guard optionKey != oldValue else { return }
            save(optionKey.rawValue, key: "optionKey", bumpsTerminalRevision: true)
        }
    }
    public var copyOnSelect: Bool {
        didSet {
            guard copyOnSelect != oldValue else { return }
            save(copyOnSelect, key: "copyOnSelect", bumpsTerminalRevision: true)
        }
    }
    public var clipboardRead: ClipboardPolicy {
        didSet {
            guard clipboardRead != oldValue else { return }
            save(clipboardRead.rawValue, key: "clipboardRead", bumpsTerminalRevision: true)
        }
    }
    public var clipboardWrite: ClipboardPolicy {
        didSet {
            guard clipboardWrite != oldValue else { return }
            save(clipboardWrite.rawValue, key: "clipboardWrite", bumpsTerminalRevision: true)
        }
    }
    public var remoteOpenURL: RemoteOpenURLPolicy {
        didSet {
            guard remoteOpenURL != oldValue else { return }
            save(remoteOpenURL.rawValue, key: "remoteOpenURL", bumpsTerminalRevision: false)
        }
    }
    public var appearance: AppearanceMode {
        didSet {
            guard appearance != oldValue else { return }
            save(appearance.rawValue, key: "appearance", bumpsTerminalRevision: true)
        }
    }
    public var showHiddenFiles: Bool {
        didSet {
            guard showHiddenFiles != oldValue else { return }
            save(showHiddenFiles, key: "showHiddenFiles", bumpsTerminalRevision: false)
        }
    }
    public var defaultSessionLaunchMode: SessionLaunchMode {
        didSet {
            guard defaultSessionLaunchMode != oldValue else { return }
            save(defaultSessionLaunchMode.rawValue, key: "defaultSessionLaunchMode", bumpsTerminalRevision: false)
        }
    }
    public var defaultAgentProvider: AgentProviderKind {
        didSet {
            guard defaultAgentProvider != oldValue else { return }
            save(defaultAgentProvider.rawValue, key: "defaultAgentProvider", bumpsTerminalRevision: false)
        }
    }

    public var notificationsEnabled: Bool {
        didSet {
            guard notificationsEnabled != oldValue else { return }
            save(notificationsEnabled, key: "notificationsEnabled", bumpsTerminalRevision: false)
        }
    }
    public var notifyOnDone: Bool {
        didSet {
            guard notifyOnDone != oldValue else { return }
            save(notifyOnDone, key: "notifyOnDone", bumpsTerminalRevision: false)
        }
    }
    public var notifyOnWaiting: Bool {
        didSet {
            guard notifyOnWaiting != oldValue else { return }
            save(notifyOnWaiting, key: "notifyOnWaiting", bumpsTerminalRevision: false)
        }
    }
    public var notifyOnError: Bool {
        didSet {
            guard notifyOnError != oldValue else { return }
            save(notifyOnError, key: "notifyOnError", bumpsTerminalRevision: false)
        }
    }
    public var notificationSound: Bool {
        didSet {
            guard notificationSound != oldValue else { return }
            save(notificationSound, key: "notificationSound", bumpsTerminalRevision: false)
        }
    }

    /// Monotonic counter incremented strictly when terminal visual/input prefs actually change.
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
        self.showHiddenFiles = d.object(forKey: p + "showHiddenFiles") as? Bool ?? false
        self.defaultSessionLaunchMode = d.string(forKey: p + "defaultSessionLaunchMode")
            .flatMap(SessionLaunchMode.init(rawValue:)) ?? .tui
        self.defaultAgentProvider = d.string(forKey: p + "defaultAgentProvider")
            .flatMap(AgentProviderKind.init(rawValue:)) ?? .agy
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
        if fontSize != Self.defaultFontSize {
            fontSize = Self.defaultFontSize
        }
    }

    private func save(_ value: Any, key: String, bumpsTerminalRevision: Bool) {
        defaults.set(value, forKey: prefix + key)
        if bumpsTerminalRevision {
            revision += 1
        }
    }
}
