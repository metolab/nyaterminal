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
        Section(L10n.text("settings.terminal")) {
            Picker(L10n.text("settings.optionKey"), selection: $preferences.optionKey) {
                Text(verbatim: L10n.text("settings.optionKey.left")).tag(OptionKeyPolicy.left)
                Text(verbatim: L10n.text("settings.optionKey.both")).tag(OptionKeyPolicy.both)
                Text(verbatim: L10n.text("settings.optionKey.none")).tag(OptionKeyPolicy.none)
            }
            .accessibilityIdentifier("settings.optionKey")
            .onChange(of: preferences.optionKey) { hub.applyPreferences() }
            Toggle(isOn: $preferences.warnsOnMultilinePaste) {
                Text(verbatim: L10n.text("settings.warnMultilinePaste"))
            }
            .accessibilityIdentifier("settings.warnMultilinePaste")
        }
    }
}
