import Foundation

/// What a pane this device makes is told about its terminal, in its shell's environment.
///
/// A program asks the terminal its background with OSC 11, and herdr's server answers that with the colors of a herdr TUI attached
/// to it, which nothing here is. With no TUI it does not answer at all, and Claude Code's "auto" theme then reads `COLORFGBG`, then
/// takes dark. So this says which of `TerminalPalette`'s two the pane will be drawn with: libghostty follows the system's light or
/// dark, which `AppComposition` reads. It is fixed when the pane is made: herdr cannot change a running shell's environment, and a
/// TUI's answer, when there is one, comes first. See "Theme" in docs/ARCHITECTURE.md.
public enum TerminalLaunchEnvironment {
    public static func forNewPane(dark: Bool) -> [String: String] {
        ["COLORFGBG": colorFGBG(dark: dark)]
    }

    /// rxvt's form: the foreground's ANSI index, then the background's. Readers look at the last: 0 to 6 or 8 is dark, so a light
    /// background is white, 15, under black, 0.
    static func colorFGBG(dark: Bool) -> String {
        dark ? "15;0" : "0;15"
    }
}
