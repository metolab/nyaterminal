import DesignSystem
import SwiftUI

/// The keyboard's way to what is about terminals as a whole, on a Mac and an iPad with a keyboard.
public struct TerminalMenus: Commands {
    private let hub: TerminalHub

    public init(hub: TerminalHub) {
        self.hub = hub
    }

    public var body: some Commands {
        CommandMenu(L10n.text("menu.terminal")) {
            Button(L10n.text("menu.fontLarger")) { hub.changeFontSize(by: 1) }
                .accessibilityIdentifier("menu.fontLarger")
                .keyboardShortcut("=")
            Button(L10n.text("menu.fontSmaller")) { hub.changeFontSize(by: -1) }
                .accessibilityIdentifier("menu.fontSmaller")
                .keyboardShortcut("-")
            Button(L10n.text("menu.fontReset")) { hub.resetFontSize() }
                .accessibilityIdentifier("menu.fontReset")
                .keyboardShortcut("0")
        }
    }
}

/// What a person can set about terminals, for a settings window.
public struct TerminalSettingsSection: View {
    @Bindable private var preferences: TerminalPreferences
    private let hub: TerminalHub

    public init(hub: TerminalHub) {
        self.hub = hub
        preferences = hub.preferences
    }

    public var body: some View {
        Section {
            Picker(L10n.text("settings.font"), selection: $preferences.font) {
                ForEach(TerminalFont.allCases, id: \.self) { font in
                    Text(verbatim: font.family).tag(font)
                }
            }
            .accessibilityIdentifier("settings.font")
            Picker(L10n.text("settings.cjkFont"), selection: $preferences.cjkFont) {
                ForEach(TerminalCJKFont.allCases, id: \.self) { font in
                    Text(verbatim: Self.name(of: font)).tag(font)
                }
            }
            .accessibilityIdentifier("settings.cjkFont")
            TerminalFontPreview(
                font: preferences.font, cjkFont: preferences.cjkFont, size: CGFloat(hub.fontSize.rounded())
            )
            Stepper(value: fontSize, in: TerminalPreferences.fontSizeRange, step: 1) {
                LabeledContent {
                    Text(verbatim: L10n.text("settings.fontSize.value \(points)"))
                        .monospacedDigit()
                        .accessibilityIdentifier("settings.fontSize.value")
                } label: {
                    Text(verbatim: L10n.text("settings.fontSize"))
                }
            }
            .accessibilityIdentifier("settings.fontSize")
            if preferences.fontSize != nil {
                Button(L10n.text("settings.fontSize.reset")) { hub.resetFontSize() }
                    .accessibilityIdentifier("settings.fontSize.reset")
            }
            Picker(L10n.text("settings.optionKey"), selection: $preferences.optionKey) {
                Text(verbatim: L10n.text("settings.optionKey.left")).tag(OptionKeyPolicy.left)
                Text(verbatim: L10n.text("settings.optionKey.both")).tag(OptionKeyPolicy.both)
                Text(verbatim: L10n.text("settings.optionKey.none")).tag(OptionKeyPolicy.none)
            }
            .accessibilityIdentifier("settings.optionKey")
            Toggle(isOn: $preferences.warnsOnMultilinePaste) {
                Text(verbatim: L10n.text("settings.warnMultilinePaste"))
            }
            .accessibilityIdentifier("settings.warnMultilinePaste")
            Toggle(isOn: $preferences.copiesOnSelect) {
                Text(verbatim: L10n.text("settings.copyOnSelect"))
            }
            .accessibilityIdentifier("settings.copyOnSelect")
        } header: {
            Text(verbatim: L10n.text("settings.terminal"))
        } footer: {
            Text(verbatim: L10n.text("settings.terminal.footer"))
        }
    }

    private var points: String { String(Int(hub.fontSize.rounded())) }

    private static func name(of font: TerminalCJKFont) -> String {
        switch font {
        case .pingFang: L10n.text("settings.cjkFont.pingFang")
        case .notoSansMonoCJK: font.family
        }
    }

    /// Whole points, as the menu's steps make them.
    private var fontSize: Binding<Float> {
        Binding(get: { hub.fontSize.rounded() }, set: { hub.setFontSize($0.rounded()) })
    }
}

/// A line of a prompt in the fonts chosen, at the size terminals are drawn at, on the terminal's own background: a menu of
/// family names says little about how a font looks.
struct TerminalFontPreview: View {
    let font: TerminalFont
    let cjkFont: TerminalCJKFont
    let size: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: size * 0.3) {
            Text(verbatim: "~/code ❯ git log --oneline  0O 1lI {}")
                .font(.custom(font.family, fixedSize: size))
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(verbatim: "❯ echo ").font(.custom(font.family, fixedSize: size))
                Text(verbatim: "你好，世界。こんにちは").font(.custom(cjkFont.family, fixedSize: size))
            }
        }
        .lineLimit(1)
        .foregroundStyle(.primary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Spacing.medium)
        .padding(.vertical, Spacing.small + 2)
        .background(Palette.terminalBackground, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: L10n.text("settings.font.preview")))
        .accessibilityIdentifier("settings.font.preview")
    }
}
