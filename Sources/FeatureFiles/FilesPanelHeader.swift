import DesignSystem
import SwiftUI
import Transfers

/// The Files panel's one line of chrome: whose files, and what can be done here.
struct FilesPanelHeader: View {
    let title: String
    let model: FileBrowserModel
    let upload: () -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: Spacing.small) {
            Label {
                // Two lines at the largest sizes, where five controls leave a word only a few letters.
                Text(verbatim: title).font(Self.titleFont).lineLimit(1...2)
            } icon: {
                Image(systemName: "folder")
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("files.title")
            Spacer(minLength: Spacing.small)
            Group {
                button(L10n.text("files.newFolder"), symbol: "folder.badge.plus", id: "files.newFolder") {
                    model.beginNewFolder()
                }
                .disabled(model.path == nil)
                button(L10n.text("files.upload"), symbol: "square.and.arrow.up", id: "files.upload", action: upload)
                    .disabled(model.path == nil)
                FileViewOptionsMenu(model: model)
                NyaEditButton().accessibilityIdentifier("files.edit")
                button(L10n.text("files.close"), symbol: "xmark", id: "files.close", action: close)
            }
            // Five controls stay on one line beside a title. Like a toolbar's, they stop growing.
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        }
        .padding(.leading, PlatformTraits.isMac ? Spacing.medium : Spacing.large)
        .padding(.trailing, Spacing.small)
        // On iOS the sheet's grabber and its rounded corners are above this: it needs room under them, or it sits cramped against the
        // top edge. A Mac's column starts right under the window's header.
        .padding(.top, PlatformTraits.isMac ? Spacing.xSmall : Spacing.large + Spacing.small)
        .padding(.bottom, PlatformTraits.isMac ? Spacing.xSmall : Spacing.small)
    }

    private static var titleFont: Font {
        PlatformTraits.isMac ? Typeface.sectionTitle : .title3.weight(.semibold)
    }

    private func button(
        _ label: String, symbol: String, id: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label { Text(verbatim: label) } icon: { Image(systemName: symbol) }
                .labelStyle(.iconOnly)
                .nyaTouchTarget()
        }
        .buttonStyle(.borderless)
        .help(label)
        .accessibilityIdentifier(id)
    }
}

/// Sort and hidden files.
struct FileViewOptionsMenu: View {
    @Bindable var model: FileBrowserModel

    var body: some View {
        Menu {
            Picker(L10n.text("files.sortBy"), selection: $model.sort.key) {
                Text(verbatim: L10n.text("files.sort.name")).tag(FileSortKey.name)
                Text(verbatim: L10n.text("files.sort.size")).tag(FileSortKey.size)
                Text(verbatim: L10n.text("files.sort.modified")).tag(FileSortKey.modified)
            }
            Toggle(isOn: $model.sort.ascending) { Text(verbatim: L10n.text("files.sort.ascending")) }
            Divider()
            Toggle(isOn: $model.showHidden) { Text(verbatim: L10n.text("files.showHidden")) }
                .accessibilityIdentifier("files.showHidden")
            Picker(L10n.text("files.conflicts"), selection: $model.conflictPolicy) {
                Text(verbatim: L10n.text("files.conflicts.ask")).tag(ConflictPolicy.ask)
                Text(verbatim: L10n.text("files.conflicts.skip")).tag(ConflictPolicy.skip)
                Text(verbatim: L10n.text("files.conflicts.overwrite")).tag(ConflictPolicy.overwrite)
                Text(verbatim: L10n.text("files.conflicts.keepBoth")).tag(ConflictPolicy.keepBoth)
            }
        } label: {
            Label {
                Text(verbatim: L10n.text("files.options"))
            } icon: {
                Image(systemName: "line.3.horizontal.decrease.circle")
            }
            .labelStyle(.iconOnly)
            .nyaTouchTarget()
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(L10n.text("files.options"))
        .accessibilityIdentifier("files.options")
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
