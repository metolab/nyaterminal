import Foundation
import NyaCore
import SwiftUI

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Compact Viewport Environment

private struct AgentCompactLayoutKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

extension EnvironmentValues {
    var agentIsCompact: Bool {
        get { self[AgentCompactLayoutKey.self] }
        set { self[AgentCompactLayoutKey.self] = newValue }
    }
}

/// High-contrast TUI-native design tokens for `NyaAgentUI`, aligned with NyaTerminal's
/// terminal canvas (`#1C1E22` dark / `#FBFBFA` light) and semantic status palette.
enum AgentTheme {
    // MARK: Surfaces

    static let canvasBackground: Color = adaptiveColor(
        light: (0xFB / 255.0, 0xFB / 255.0, 0xFA / 255.0),
        dark: (0x1C / 255.0, 0x1E / 255.0, 0x22 / 255.0)
    )

    static let dockBackground: Color = adaptiveColor(
        light: (0xF3 / 255.0, 0xF4 / 255.0, 0xF2 / 255.0),
        dark: (0x18 / 255.0, 0x1A / 255.0, 0x1F / 255.0)
    )

    static let panelBackground: Color = adaptiveColor(
        light: (0xEC / 255.0, 0xEE / 255.0, 0xED / 255.0),
        dark: (0x22 / 255.0, 0x26 / 255.0, 0x2D / 255.0)
    )

    /// Preserved aliases used by `NewSessionSheet`.
    static let chromeBackground: Color = dockBackground
    static let cardBackground: Color = panelBackground

    static let userStripBackground: Color = adaptiveColor(
        light: (0, 0, 0),
        dark: (1, 1, 1),
        lightAlpha: 0.05,
        darkAlpha: 0.068
    )

    static let codeBackground: Color = adaptiveColor(
        light: (0, 0, 0),
        dark: (1, 1, 1),
        lightAlpha: 0.04,
        darkAlpha: 0.05
    )

    static let inlineCodeBackground: Color = adaptiveColor(
        light: (0, 0, 0),
        dark: (1, 1, 1),
        lightAlpha: 0.065,
        darkAlpha: 0.085
    )

    static let inlineCodeFg: Color = adaptiveColor(
        light: (0x05 / 255.0, 0x50 / 255.0, 0xAE / 255.0),
        dark: (0x93 / 255.0, 0xC5 / 255.0, 0xFD / 255.0)
    )

    /// Claude Code warm coral/terracotta accent for active spinner & working indicators.
    static let claudeWarm: Color = adaptiveColor(
        light: (0xC2 / 255.0, 0x55 / 255.0, 0x2D / 255.0),
        dark: (0xE0 / 255.0, 0x7A / 255.0, 0x5F / 255.0)
    )

    /// Shared horizontal inset matching Claude Code's breathing margins (no harsh 100%-width bars).
    static func horizontalInset(isCompact: Bool) -> CGFloat {
        isCompact ? 12 : 20
    }

    static let rowHover: Color = adaptiveColor(
        light: (0, 0, 0),
        dark: (1, 1, 1),
        lightAlpha: 0.055,
        darkAlpha: 0.075
    )

    static let rowSelected: Color = adaptiveColor(
        light: (0, 0, 0),
        dark: (1, 1, 1),
        lightAlpha: 0.10,
        darkAlpha: 0.12
    )

    static let subtleFill: Color = rowHover
    static let strongFill: Color = rowSelected

    static let activeAgentBackground: Color = adaptiveColor(
        light: (9 / 255.0, 105 / 255.0, 218 / 255.0),
        dark: (124 / 255.0, 196 / 255.0, 250 / 255.0),
        lightAlpha: 0.10,
        darkAlpha: 0.15
    )

    // MARK: Crisp Lines & Rails

    static let hairline: Color = adaptiveColor(
        light: (0, 0, 0),
        dark: (1, 1, 1),
        lightAlpha: 0.12,
        darkAlpha: 0.13
    )

    static let hairlineStrong: Color = adaptiveColor(
        light: (0, 0, 0),
        dark: (1, 1, 1),
        lightAlpha: 0.22,
        darkAlpha: 0.22
    )

    static let rail: Color = adaptiveColor(
        light: (0, 0, 0),
        dark: (1, 1, 1),
        lightAlpha: 0.24,
        darkAlpha: 0.25
    )

    // MARK: High-Contrast Text Hierarchy

    static let fg: Color = adaptiveColor(
        light: (0x11 / 255.0, 0x13 / 255.0, 0x17 / 255.0),
        dark: (0xF3 / 255.0, 0xF5 / 255.0, 0xF9 / 255.0)
    )

    static let fgSoft: Color = adaptiveColor(
        light: (0x2C / 255.0, 0x33 / 255.0, 0x3D / 255.0),
        dark: (0xD2 / 255.0, 0xD8 / 255.0, 0xE3 / 255.0)
    )

    static let fgDim: Color = adaptiveColor(
        light: (0x52 / 255.0, 0x5C / 255.0, 0x6A / 255.0),
        dark: (0x9A / 255.0, 0xA4 / 255.0, 0xB4 / 255.0)
    )

    static let fgMuted: Color = adaptiveColor(
        light: (0x6E / 255.0, 0x77 / 255.0, 0x85 / 255.0),
        dark: (0x76 / 255.0, 0x80 / 255.0, 0x92 / 255.0)
    )

    // MARK: Functional Accents

    static let accent: Color = adaptiveColor(
        light: (0x09 / 255.0, 0x69 / 255.0, 0xDA / 255.0),
        dark: (0x7C / 255.0, 0xC4 / 255.0, 0xFA / 255.0)
    )

    static let green: Color = adaptiveColor(
        light: (0x16 / 255.0, 0xA3 / 255.0, 0x4A / 255.0),
        dark: (0x4A / 255.0, 0xDE / 255.0, 0x80 / 255.0)
    )

    static let orange: Color = adaptiveColor(
        light: (0xEA / 255.0, 0x58 / 255.0, 0x0C / 255.0),
        dark: (0xFB / 255.0, 0x92 / 255.0, 0x3C / 255.0)
    )

    static let red: Color = adaptiveColor(
        light: (0xDC / 255.0, 0x26 / 255.0, 0x26 / 255.0),
        dark: (0xF8 / 255.0, 0x71 / 255.0, 0x71 / 255.0)
    )

    static let teal: Color = adaptiveColor(
        light: (0x02 / 255.0, 0x84 / 255.0, 0xC7 / 255.0),
        dark: (0x38 / 255.0, 0xBD / 255.0, 0xF8 / 255.0)
    )

    static let purple: Color = adaptiveColor(
        light: (0x7C / 255.0, 0x3A / 255.0, 0xED / 255.0),
        dark: (0xC0 / 255.0, 0x84 / 255.0, 0xFC / 255.0)
    )

    static let amber: Color = adaptiveColor(
        light: (0xD9 / 255.0, 0x77 / 255.0, 0x06 / 255.0),
        dark: (0xFB / 255.0, 0xBF / 255.0, 0x24 / 255.0)
    )

    // MARK: Diff Colors

    static let diffAddFg: Color = adaptiveColor(
        light: (0x15 / 255.0, 0x80 / 255.0, 0x3D / 255.0),
        dark: (0x86 / 255.0, 0xEF / 255.0, 0xAC / 255.0)
    )

    static let diffAddBg: Color = adaptiveColor(
        light: (0x16 / 255.0, 0xA3 / 255.0, 0x4A / 255.0),
        dark: (0x4A / 255.0, 0xDE / 255.0, 0x80 / 255.0),
        lightAlpha: 0.11,
        darkAlpha: 0.14
    )

    static let diffDelFg: Color = adaptiveColor(
        light: (0xB9 / 255.0, 0x1C / 255.0, 0x1C / 255.0),
        dark: (0xFC / 255.0, 0xA5 / 255.0, 0xA5 / 255.0)
    )

    static let diffDelBg: Color = adaptiveColor(
        light: (0xDC / 255.0, 0x26 / 255.0, 0x26 / 255.0),
        dark: (0xF8 / 255.0, 0x71 / 255.0, 0x71 / 255.0),
        lightAlpha: 0.11,
        darkAlpha: 0.15
    )

    static let diffHunkFg: Color = accent

    // MARK: Semantic Status Aliases

    static let statusWorking: Color = orange
    static let statusDone: Color = teal
    static let statusWaiting: Color = red
    static let statusError: Color = red
    static let statusIdle: Color = fgDim

    static func mono(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }

    static func adaptiveColor(
        light: (Double, Double, Double),
        dark: (Double, Double, Double),
        lightAlpha: Double = 1.0,
        darkAlpha: Double = 1.0
    ) -> Color {
        #if canImport(AppKit)
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let c = isDark ? dark : light
            let a = isDark ? darkAlpha : lightAlpha
            return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: a)
        })
        #elseif canImport(UIKit)
        Color(uiColor: UIColor { traits in
            let isDark = traits.userInterfaceStyle == .dark
            let c = isDark ? dark : light
            let a = isDark ? darkAlpha : lightAlpha
            return UIColor(red: c.0, green: c.1, blue: c.2, alpha: a)
        })
        #else
        Color(red: dark.0, green: dark.1, blue: dark.2, opacity: darkAlpha)
        #endif
    }

    static func agentStatusColor(_ status: String) -> Color {
        switch status.lowercased() {
        case "working": return statusWorking
        case "waiting": return statusWaiting
        case "done": return statusDone
        case "error": return statusError
        default: return green
        }
    }

    static func agentStatusLabel(_ status: String) -> String {
        switch status.lowercased() {
        case "working": return "working"
        case "waiting": return "waiting"
        case "done": return "done"
        case "error": return "error"
        default: return "active"
        }
    }

    static func subagentStatusColor(_ status: SubagentStatus) -> Color {
        switch status {
        case .running: return statusWorking
        case .waiting: return statusWaiting
        case .completed: return statusDone
        case .failed: return statusError
        case .cancelled: return statusIdle
        }
    }

    static func meterColor(fraction: Double) -> Color {
        if fraction >= 0.85 { return red }
        if fraction >= 0.35 { return amber }
        return green
    }

    static func contextMeterColor(fraction: Double) -> Color {
        if fraction >= 0.88 { return red }
        if fraction >= 0.65 { return amber }
        return accent
    }
}

enum AgentPasteboard {
    static func copy(_ text: String) {
        #if canImport(AppKit)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        #elseif canImport(UIKit)
        UIPasteboard.general.string = text
        #endif
    }
}

enum AgentFormatters {
    static func tokens(_ value: UInt64) -> String {
        if value >= 1_000_000 {
            let m = Double(value) / 1_000_000.0
            let rounded = (m * 10).rounded() / 10
            if rounded == rounded.rounded() {
                return String(format: "%.0fM", rounded)
            }
            return String(format: "%.1fM", rounded)
        }
        if value >= 1_000 {
            let k = Double(value) / 1_000.0
            return k >= 100 ? String(format: "%.0fk", k) : String(format: "%.1fk", k)
        }
        return "\(value)"
    }

    private static let decimalNumberFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        return f
    }()

    private static let isoFractionalFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoBasicFormatter = ISO8601DateFormatter()

    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    static func exactTokens(_ value: UInt64) -> String {
        decimalNumberFormatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    static func percent(_ fraction: Double) -> String {
        let clamped = min(max(fraction, 0), 1) * 100
        if clamped > 0 && clamped < 1 {
            return String(format: "%.1f%%", clamped)
        }
        return String(format: "%.0f%%", clamped)
    }

    static func costUSD(_ usd: Double) -> String {
        if usd < 0.01 && usd > 0 {
            return String(format: "$%.4f", usd)
        }
        if usd < 1.0 && usd > 0 {
            return String(format: "$%.3f", usd)
        }
        return String(format: "$%.2f", usd)
    }

    static func shortFileName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let stripped = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        if let lastSlash = stripped.lastIndex(of: "/") {
            let name = String(stripped[stripped.index(after: lastSlash)...])
            return name.isEmpty ? stripped : name
        }
        return stripped
    }

    static func compactPath(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        #if os(macOS)
        let home = NSHomeDirectory()
        if raw == home { return "~" }
        if raw.hasPrefix(home + "/") {
            return "~" + raw.dropFirst(home.count)
        }
        #endif
        if raw == "/root" { return "~" }
        if raw.hasPrefix("/root/") {
            return "~" + raw.dropFirst("/root".count)
        }
        for prefix in ["/Users/", "/home/"] where raw.hasPrefix(prefix) {
            let rest = raw.dropFirst(prefix.count)
            if let slash = rest.firstIndex(of: "/") {
                return "~" + rest[slash...]
            }
            return "~"
        }
        return raw
    }

    static func displayRelativePath(_ raw: String, cwd: String?) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let cwd, !cwd.isEmpty {
            let normalizedCwd = cwd.hasSuffix("/") ? cwd : cwd + "/"
            if trimmed.hasPrefix(normalizedCwd) {
                return String(trimmed.dropFirst(normalizedCwd.count))
            }
        }
        return compactPath(trimmed)
    }

    static func resolveFilePath(_ rawPath: String, relativeTo cwd: String?) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") {
            return trimmed
        }
        guard let cwd, !cwd.isEmpty else { return trimmed }
        if cwd.hasSuffix("/") {
            return cwd + trimmed
        }
        return cwd + "/" + trimmed
    }

    static func resetTimeDisplay(_ isoOrLabel: String) -> String {
        guard let date = parseISO8601(isoOrLabel) else { return isoOrLabel }
        let delta = date.timeIntervalSinceNow
        if delta <= 0 {
            return "soon"
        }
        let mins = Int(delta / 60)
        if mins < 60 {
            return "\(max(1, mins))m"
        }
        let hours = mins / 60
        if hours < 24 {
            return clockFormatter.string(from: date)
        }
        let days = hours / 24
        let remHours = hours % 24
        return remHours > 0 ? "\(days)d \(remHours)h" : "\(days)d"
    }

    private static func parseISO8601(_ raw: String) -> Date? {
        if let d = isoFractionalFormatter.date(from: raw) { return d }
        return isoBasicFormatter.date(from: raw)
    }

    static func prettyJSON(_ raw: String) -> String {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let prettyData = try? JSONSerialization.data(
                withJSONObject: obj,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
              ),
              let str = String(data: prettyData, encoding: .utf8) else {
            return raw
        }
        return str
    }

    static func jsonStringField(_ rawJSON: String?, keys: [String]) -> String? {
        guard let rawJSON,
              let data = rawJSON.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        for key in keys {
            if let value = obj[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    static func compactToolVerb(for tool: AgentTimelineItem.ToolCallPayload) -> String {
        let lowerName = tool.name.lowercased()
        switch tool.category {
        case .fileRead:
            return "Read"
        case .fileEdit:
            if lowerName.contains("write") || lowerName.contains("create") {
                return "Write"
            }
            return "Update"
        case .shell:
            return "Bash"
        case .search:
            if lowerName.contains("glob") || lowerName.contains("find") {
                return "Glob"
            }
            return "Grep"
        case .web:
            return "Web"
        case .mcp:
            return "MCP"
        case .subagent:
            return "Agent"
        case .plan:
            return "Plan"
        case .question:
            return "Ask"
        case .other:
            if tool.childNodeId != nil { return "Agent" }
            let clean = tool.name
                .split(whereSeparator: { $0 == "_" || $0 == "-" || $0 == "." || $0 == ":" })
                .last
                .map(String.init) ?? tool.name
            if clean.isEmpty { return "Tool" }
            let capped = clean.prefix(1).uppercased() + clean.dropFirst()
            return String(capped.prefix(8))
        }
    }

    static func extractFilePath(from tool: AgentTimelineItem.ToolCallPayload) -> String? {
        if let diffPath = tool.diff?.path.trimmingCharacters(in: .whitespacesAndNewlines),
           !diffPath.isEmpty {
            return diffPath
        }
        if let jsonPath = jsonStringField(
            tool.inputJson,
            keys: ["path", "file_path", "filePath", "Path", "TargetFile", "AbsolutePath", "file"]
        ) {
            return jsonPath
        }
        if tool.category == .fileRead || tool.category == .fileEdit {
            let title = tool.title.trimmingCharacters(in: .whitespacesAndNewlines)
            for prefix in ["Read ", "Edit ", "Update ", "Write ", "Create ", "View ", "Open "] {
                if title.hasPrefix(prefix) {
                    let candidate = String(title.dropFirst(prefix.count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !candidate.isEmpty && !candidate.contains(" ") {
                        return candidate
                    }
                }
            }
        }
        return nil
    }

    static func extractPrimaryCommand(from rawJSON: String?) -> String? {
        jsonStringField(rawJSON, keys: ["command", "cmd", "CommandLine", "script", "pattern", "query", "url"])
    }

    static func extractPrimaryCommand(from tool: AgentTimelineItem.ToolCallPayload) -> String? {
        extractPrimaryCommand(from: tool.inputJson)
    }

    static func compactConfigValueLabel(_ option: AgentConfigOption) -> String {
        let raw = option.options.first(where: { $0.value == option.currentValue })?.name
            ?? option.currentValue
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return option.name }
        if option.category == .effort || option.category == .mode {
            return trimmed.lowercased()
        }
        return trimmed
    }
}
