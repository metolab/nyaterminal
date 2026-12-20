import Foundation

/// Global update source selection shared across macOS Sparkle auto-updates and Host daemon upgrades.
public enum UpdateSourceMode: String, CaseIterable, Identifiable, Sendable {
    case auto
    case github
    case cnb
    case custom

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .auto: return "Auto (Fastest)"
        case .github: return "GitHub"
        case .cnb: return "CNB (China Mirror)"
        case .custom: return "Custom Mirror"
        }
    }
}

/// Release channel for Host daemon updates.
public enum UpdateChannelMode: String, CaseIterable, Identifiable, Sendable {
    case stable
    case beta

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .stable: return "Stable"
        case .beta: return "Beta"
        }
    }
}
