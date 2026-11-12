import DesignSystem
import SwiftUI
import Transfers

/// The Files panel's one line of chrome on iOS: whose files, and one menu of what can be done here. The panel is closed from the
/// window's own Files button, or on a phone by pulling its sheet down. A Mac's has none: its list's empty part has the menu.
struct FilesPanelHeader: View {
    let title: String
    let model: FileBrowserModel
    let upload: () -> Void

    var body: some View {
        HStack(spacing: Spacing.small) {
            Label {
                // One line: a long name is cut in its middle, where the start and the end say which machine it is.
                Text(verbatim: title).font(Typeface.sectionTitle).lineLimit(1).truncationMode(.middle)
            } icon: {
                Image(systemName: "folder")
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("files.title")
            Spacer(minLength: Spacing.small)
            Group {
                FilesActionsMenu(model: model, upload: upload)
                NyaEditButton().accessibilityIdentifier("files.edit")
            }
            // Like a toolbar's, they stop growing.
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        }
        .padding(.leading, PlatformTraits.isMac ? Spacing.medium : Spacing.large)
        .padding(.trailing, PlatformTraits.isMac ? Spacing.small : Spacing.medium)
        // On iOS the sheet's grabber and its rounded corners are above this: it needs room under them, or it sits cramped against the
        // top edge. A Mac's column starts right under the window's header.
        .padding(.top, PlatformTraits.isMac ? Spacing.xSmall : Spacing.large)
        .padding(.bottom, PlatformTraits.isMac ? Spacing.xSmall : Spacing.small)
    }
}

/// Everything the header can do, in one menu: make a folder, upload, and how the list is sorted and what it shows.
struct FilesActionsMenu: View {
    @Bindable var model: FileBrowserModel
    let upload: () -> Void

    var body: some View {
        Menu {
            Section {
                Button {
                    model.beginNewFolder()
                } label: {
                    Self.label(L10n.text("files.newFolder"), "folder.badge.plus")
                }
                .disabled(model.path == nil)
                .accessibilityIdentifier("files.newFolder")
                Button(action: upload) {
                    Self.label(L10n.text("files.upload"), "square.and.arrow.up")
                }
                .disabled(model.path == nil)
                .accessibilityIdentifier("files.upload")
            }
            Section {
                Picker(selection: $model.sort.key) {
                    Text(verbatim: L10n.text("files.sort.name")).tag(FileSortKey.name)
                    Text(verbatim: L10n.text("files.sort.size")).tag(FileSortKey.size)
                    Text(verbatim: L10n.text("files.sort.modified")).tag(FileSortKey.modified)
                } label: {
                    Self.label(L10n.text("files.sortBy"), "arrow.up.arrow.down")
                }
                .pickerStyle(.menu)
                Toggle(isOn: $model.sort.ascending) { Text(verbatim: L10n.text("files.sort.ascending")) }
                Toggle(isOn: $model.showHidden) {
                    Self.label(L10n.text("files.showHidden"), "eye")
                }
                .accessibilityIdentifier("files.showHidden")
            }
            Picker(selection: $model.conflictPolicy) {
                Text(verbatim: L10n.text("files.conflicts.ask")).tag(ConflictPolicy.ask)
                Text(verbatim: L10n.text("files.conflicts.skip")).tag(ConflictPolicy.skip)
                Text(verbatim: L10n.text("files.conflicts.overwrite")).tag(ConflictPolicy.overwrite)
                Text(verbatim: L10n.text("files.conflicts.keepBoth")).tag(ConflictPolicy.keepBoth)
            } label: {
                Self.label(L10n.text("files.conflicts"), "doc.on.doc")
            }
            .pickerStyle(.menu)
        } label: {
            Label {
                Text(verbatim: L10n.text("files.actions"))
            } icon: {
                Image(systemName: "ellipsis.circle")
            }
            .labelStyle(.iconOnly)
            .nyaTouchTarget()
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(L10n.text("files.actions"))
        .accessibilityIdentifier("files.actions")
    }

    private static func label(_ text: String, _ symbol: String) -> some View {
        Label { Text(verbatim: text) } icon: { Image(systemName: symbol) }
    }
}

/// A file on its way to Quick Look: how far, and the way to stop. Anything bigger than a few megabytes takes a moment over SSH.
struct QuickLookFetchBar: View {
    let quickLook: FileQuickLook

    var body: some View {
        switch quickLook.state {
        case .fetching(let name, let fraction):
            HStack(spacing: Spacing.medium) {
                ProgressView(value: fraction).frame(maxWidth: 120)
                Text(verbatim: L10n.text("files.quickLook.fetching \(name)"))
                    .font(Typeface.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                Button(L10n.text("files.quickLook.cancel")) { quickLook.end() }
                    .accessibilityIdentifier("files.quickLook.cancel")
            }
            .padding(.horizontal, Spacing.medium)
            .padding(.vertical, Spacing.small)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("files.quickLook.fetching")
        case .failed(let why):
            HStack(spacing: Spacing.medium) {
                Text(verbatim: why).font(Typeface.caption).foregroundStyle(Palette.warning).lineLimit(2)
                Spacer(minLength: 0)
                Button(L10n.text("common.ok")) { quickLook.end() }
                    .accessibilityIdentifier("files.quickLook.dismiss")
            }
            .padding(.horizontal, Spacing.medium)
            .padding(.vertical, Spacing.small)
            .accessibilityIdentifier("files.quickLook.failed")
        default:
            EmptyView()
        }
    }
}
