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

/// Bundled open-source programming fonts matching legacy NyaTerminal.
public enum TerminalFontPreset: String, CaseIterable, Identifiable {
    case jetBrainsMono = "JetBrains Mono"
    case firaCode = "Fira Code"
    case cascadiaCode = "Cascadia Code"
    case sourceCodePro = "Source Code Pro"
    case ibmPlexMono = "IBM Plex Mono"
    case hack = "Hack"

    public var id: String { rawValue }
    public var family: String { rawValue }
}

/// Bundled & system CJK fallback fonts matching legacy NyaTerminal.
public enum TerminalCJKFontPreset: String, CaseIterable, Identifiable {
    case pingFang = "PingFang SC"
    case notoSansMonoCJK = "Noto Sans Mono CJK SC"

    public var id: String { rawValue }
    public var family: String { rawValue }

    public var displayName: String {
        switch self {
        case .pingFang: return "PingFang SC (System)"
        case .notoSansMonoCJK: return "Noto Sans Mono CJK SC"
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
    public static let defaultFontFamily: String = TerminalFontPreset.jetBrainsMono.family
    public static let defaultCJKFontFamily: String = TerminalCJKFontPreset.pingFang.family

    /// Primary monospace font family (supports bundled presets, any installed system font, or custom family name).
    public var fontFamily: String {
        didSet { save(fontFamily, key: "fontFamily") }
    }
    /// Secondary CJK fallback font family (supports PingFang SC, bundled Noto Sans Mono CJK SC, or custom family name).
    public var cjkFontFamily: String {
        didSet { save(cjkFontFamily, key: "cjkFontFamily") }
    }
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

        // Migrate any earlier invalid "SF Mono" value cleanly to "JetBrains Mono"
        let savedFont = d.string(forKey: p + "fontFamily") ?? d.string(forKey: p + "font")
        if let savedFont, !savedFont.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, savedFont != "SF Mono" {
            self.fontFamily = savedFont
        } else {
            self.fontFamily = Self.defaultFontFamily
        }

        let savedCJK = d.string(forKey: p + "cjkFontFamily") ?? d.string(forKey: p + "cjkFont")
        if let savedCJK, !savedCJK.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.cjkFontFamily = savedCJK
        } else {
            self.cjkFontFamily = Self.defaultCJKFontFamily
        }

        let sz = d.float(forKey: p + "fontSize")
        self.fontSize = sz > 0 ? min(max(sz, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound) : Self.defaultFontSize
        self.optionKey = d.string(forKey: p + "optionKey").flatMap(OptionKeyPolicy.init(rawValue:)) ?? .left
        self.copyOnSelect = d.object(forKey: p + "copyOnSelect") as? Bool ?? true
        self.clipboardRead = d.string(forKey: p + "clipboardRead").flatMap(ClipboardPolicy.init(rawValue:)) ?? .ask
        self.clipboardWrite = d.string(forKey: p + "clipboardWrite").flatMap(ClipboardPolicy.init(rawValue:)) ?? .allow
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
        if ["fontFamily", "cjkFontFamily", "fontSize", "optionKey", "copyOnSelect", "clipboardRead", "clipboardWrite", "appearance"].contains(key) {
            revision += 1
        }
    }
}
