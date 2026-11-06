import Foundation
import TerminalBackend

/// The terminal's colors. Light and dark follow the system.
struct TerminalPalette {
    let background: String
    let foreground: String
    let cursor: String
    let selection: String
    /// See "Theme" in the M3 decisions in docs/ARCHITECTURE.md.
    let minimumContrast: Double
    /// The 16 ANSI colors.
    let ansi: [String]

    static let light = TerminalPalette(
        background: "FBFBFA", foreground: "1F2328", cursor: "1F6FEB", selection: "C8DAF8", minimumContrast: 3,
        ansi: [
            "#24292F", "#B3261E", "#2A7D2E", "#946100", "#0B5CAD", "#7A3E9D", "#0A7A8C", "#6E7781",
            "#57606A", "#D1242F", "#3A9A3F", "#B58105", "#1F6FEB", "#A347BA", "#118EA3", "#8C959F"
        ]
    )

    /// As a backend tells a server, for a program that asks.
    func colors(isDark: Bool) -> TerminalColors {
        TerminalColors(
            isDark: isDark, foreground: Self.rgb(foreground), background: Self.rgb(background),
            palette: ansi.map(Self.rgb)
        )
    }

    private static func rgb(_ hex: String) -> UInt32 {
        UInt32(hex.hasPrefix("#") ? String(hex.dropFirst()) : hex, radix: 16) ?? 0
    }

    static let dark = TerminalPalette(
        background: "1C1E22", foreground: "D8DADD", cursor: "D8DADD", selection: "3A4A63", minimumContrast: 3,
        ansi: [
            "#32363C", "#F0716B", "#7FC97F", "#E5C07B", "#6CB0F2", "#C792EA", "#6CCFD8", "#C9CDD2",
            "#5C6370", "#FF8A84", "#98DB98", "#F2D08A", "#8AC2F7", "#D6A8F0", "#8ADDE5", "#F2F3F4"
        ]
    )
}
