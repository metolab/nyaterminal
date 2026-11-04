import DesignSystem
import Domain
import MachineRuntime
import SwiftUI

/// How a state is drawn in the sidebar: the system's dots (the default), herdr's own characters, or the system's icons.
public enum SidebarStatusStyle: String, CaseIterable, Sendable {
    case dots, glyphs, icons
}

/// The sidebar's typeface: the system's, or a monospaced one as in herdr's terminal.
public enum SidebarFontStyle: String, CaseIterable, Sendable {
    case system, monospaced
}

/// Where the sidebar's choices are kept, for `@AppStorage`. Each machine can choose its own second line on its page in Settings,
/// which wins over `detail` here.
public enum SidebarSettingKeys {
    public static let detail = "sidebar.workspaceDetail"
    public static let status = "sidebar.statusStyle"
    public static let font = "sidebar.font"
    public static let connectionWords = "sidebar.connectionWords"
}

extension WorkspaceDetailLine {
    static let standard = WorkspaceDetailLine.branch

    var title: String {
        switch self {
        case .branch: L10n.text("detailLine.branch")
        case .directory: L10n.text("detailLine.directory")
        case .path: L10n.text("detailLine.path")
        case .agent: L10n.text("detailLine.agent")
        case .title: L10n.text("detailLine.title.pane")
        case .none: L10n.text("detailLine.none")
        }
    }
}

/// The sidebar in Settings: its own page on iOS, part of the General tab on a Mac.
public struct SidebarSettingsSection: View {
    @AppStorage(SidebarSettingKeys.detail) private var detail = WorkspaceDetailLine.standard
    @AppStorage(SidebarSettingKeys.status) private var status = SidebarStatusStyle.dots
    @AppStorage(SidebarSettingKeys.font) private var font = SidebarFontStyle.system
    @AppStorage(SidebarSettingKeys.connectionWords) private var connectionWords = true

    public init() {}

    public var body: some View {
        Section {
            Picker(L10n.text("detailLine.setting"), selection: $detail) {
                ForEach(WorkspaceDetailLine.allCases, id: \.self) { Text(verbatim: $0.title).tag($0) }
            }
            .accessibilityIdentifier("settings.workspaceDetail")
            Picker(L10n.text("sidebar.setting.status"), selection: $status) {
                Text(verbatim: L10n.text("sidebar.status.dots")).tag(SidebarStatusStyle.dots)
                Text(verbatim: L10n.text("sidebar.status.glyphs")).tag(SidebarStatusStyle.glyphs)
                Text(verbatim: L10n.text("sidebar.status.icons")).tag(SidebarStatusStyle.icons)
            }
            .accessibilityIdentifier("settings.sidebarStatus")
            Picker(L10n.text("sidebar.setting.font"), selection: $font) {
                Text(verbatim: L10n.text("sidebar.font.system")).tag(SidebarFontStyle.system)
                Text(verbatim: L10n.text("sidebar.font.monospaced")).tag(SidebarFontStyle.monospaced)
            }
            .accessibilityIdentifier("settings.sidebarFont")
            Toggle(isOn: $connectionWords) { Text(verbatim: L10n.text("sidebar.setting.connectionWords")) }
                .accessibilityIdentifier("settings.sidebarConnectionWords")
        } header: {
            Text(verbatim: L10n.text("sidebar.setting.section"))
        } footer: {
            Text(verbatim: L10n.text("sidebar.setting.footer"))
        }
    }
}
