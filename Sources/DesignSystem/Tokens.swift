import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

public enum Spacing {
    public static let xSmall: CGFloat = 2
    public static let small: CGFloat = 4
    public static let medium: CGFloat = 8
    public static let large: CGFloat = 16
    public static let xLarge: CGFloat = 24
}

public enum Radius {
    public static let small: CGFloat = 4
    public static let medium: CGFloat = 8
    public static let large: CGFloat = 12
}

/// Semantic colors. All of them adapt to light, dark and increased contrast by themselves.
public enum Palette {
    public static let success = Color.green
    public static let warning = Color.orange
    public static let failure = Color.red
    public static let inactive = Color.secondary
    public static let accentText = Color.accentColor
    /// An agent at work.
    public static let working = Color.blue
    /// A faint surface behind grouped content, such as a fingerprint.
    public static let insetSurface = Color.primary.opacity(0.06)
    /// A tag's background.
    public static let tagSurface = Color.primary.opacity(0.08)
    /// Small text that can be pressed, such as a path's parts. The system blue reads at about 3.4:1 on a grouped light background,
    /// under the 4.5 small text needs. This is about 6:1 in the light and 7:1 in the dark.
    public static let linkText = Color.adaptive(light: RGB(0.0, 0.34, 0.80), dark: RGB(0.42, 0.70, 1.0))
    /// A terminal's background, for chrome that should read as part of the terminal, such as a Mac's header above it. The same as
    /// `TerminalPalette`'s, FBFBFA and 1C1E22.
    public static let terminalBackground = Color.adaptive(
        light: RGB(0xFB / 255, 0xFB / 255, 0xFA / 255), dark: RGB(0x1C / 255, 0x1E / 255, 0x22 / 255)
    )
}

/// Colours of code in a preview, as Xcode's default themes have them, light and dark.
public enum CodePalette {
    public static let keyword = Color.adaptive(light: RGB(0.61, 0.14, 0.58), dark: RGB(0.99, 0.37, 0.64))
    public static let string = Color.adaptive(light: RGB(0.77, 0.10, 0.09), dark: RGB(0.99, 0.42, 0.36))
    public static let number = Color.adaptive(light: RGB(0.11, 0.0, 0.81), dark: RGB(0.82, 0.75, 0.41))
    public static let comment = Color.adaptive(light: RGB(0.36, 0.42, 0.47), dark: RGB(0.47, 0.53, 0.58))
    public static let type = Color.adaptive(light: RGB(0.04, 0.31, 0.47), dark: RGB(0.36, 0.85, 1.0))
    public static let attribute = Color.adaptive(light: RGB(0.51, 0.27, 0.11), dark: RGB(0.75, 0.52, 0.33))
    /// Line numbers, quieter than the text.
    public static let gutter = Color.secondary.opacity(0.7)
    /// Behind the line a link pointed at.
    public static let markedLine = Color.accentColor.opacity(0.16)
}

/// A color's sRGB components, from 0 to 1.
struct RGB {
    let red, green, blue: Double

    init(_ red: Double, _ green: Double, _ blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }
}

extension Color {
    /// One color in the light, another in the dark, followed as the appearance changes.
    static func adaptive(light: RGB, dark: RGB) -> Color {
        #if os(macOS)
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)
        })
        #else
        Color(uiColor: UIColor { traits in
            let rgb = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)
        })
        #endif
    }
}

/// Text styles. All are relative, so they follow Dynamic Type.
public enum Typeface {
    public static let rowTitle = Font.body
    public static let rowSubtitle = Font.subheadline
    public static let caption = Font.caption
    public static let code = Font.system(.callout, design: .monospaced)
    public static let sectionTitle = Font.headline
}
