import DesignSystem
import SwiftUI

/// What can be done to one row, or to the rows a Mac's table has selected, in whichever menu shows it.
struct FileRowMenu: View {
    let rows: [FileRow]
    let model: FileBrowserModel
    let download: ([FileRow]) -> Void

    private var single: FileRow? { rows.count == 1 ? rows.first : nil }

    var body: some View {
        if let row = single {
            Button(L10n.text("files.open")) { model.open(row) }
                .accessibilityIdentifier("files.menu.open")
            if !row.isDirectory {
                Button(L10n.text("files.quickLook")) { model.beginQuickLook(row) }
                    .accessibilityIdentifier("files.menu.quickLook")
                Button(L10n.text("files.preview")) { model.beginPreview(row) }
                    .accessibilityIdentifier("files.menu.preview")
            }
            Divider()
        }
        if !rows.isEmpty {
            Button(L10n.text("files.download")) { download(rows) }
                .accessibilityIdentifier("files.menu.download")
        }
        if let row = single {
            Button(L10n.text("files.rename")) { model.beginRename(row) }
                .accessibilityIdentifier("files.menu.rename")
        }
        if !rows.isEmpty {
            Divider()
            Button(L10n.text("files.delete"), role: .destructive) { model.requestDelete(rows) }
                .accessibilityIdentifier("files.menu.delete")
        }
    }
}

/// A row as the Files app has it on iOS: the kind's icon, the name, and below it when and how big. A tap opens it.
struct FileRowView: View {
    let row: FileRow
    let permissions: String
    let open: () -> Void

    private var details: String {
        var parts = [row.modifiedText]
        if !row.isDirectory { parts.append(row.sizeText) }
        return parts.filter { $0 != "--" }.joined(separator: " – ")
    }

    var body: some View {
        HStack(spacing: Spacing.medium + 2) {
            FileIcon(name: row.name, kind: row.iconKind)
                .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: row.displayName).font(.callout).lineLimit(1).truncationMode(.middle)
                if !details.isEmpty {
                    // Caption, not smaller: the audit measured caption 2's grey as too faint, and it stopped growing with the type.
                    Text(verbatim: details).font(Typeface.caption).foregroundStyle(.secondary).lineLimit(1...2)
                }
            }
            Spacer(minLength: 0)
            if row.isDirectory {
                Image(systemName: "chevron.right")
                    .font(Typeface.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: open)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: row.displayName))
        .accessibilityValue(Text(verbatim: [row.kindText, details, permissions].filter { !$0.isEmpty }
            .joined(separator: ", ")))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, open)
        .accessibilityIdentifier("files.row.\(row.displayName)")
    }
}

/// Where the browser is, as a path bar: up, then home and every folder down to here, each a button, the last the folder itself.
/// Home stays put outside the part that scrolls, since a long path scrolls to its end.
struct FilePathBar: View {
    let model: FileBrowserModel

    private var isAtRoot: Bool { model.path?.value == "/" || model.path == nil }

    var body: some View {
        HStack(spacing: Spacing.small) {
            Button {
                model.goUp()
            } label: {
                Image(systemName: "chevron.up").font(Typeface.caption.weight(.semibold)).modifier(PathBarTarget())
            }
            .buttonStyle(.borderless)
            .disabled(isAtRoot)
            .help(L10n.text("files.up"))
            .accessibilityLabel(Text(verbatim: L10n.text("files.up")))
            .accessibilityIdentifier("files.up")
            Divider().frame(height: 14)
            Button {
                model.goHome()
            } label: {
                Image(systemName: "house.fill").font(Typeface.caption).foregroundStyle(.secondary)
                    .modifier(PathBarTarget())
            }
            .buttonStyle(.borderless)
            .help(L10n.text("files.home"))
            .accessibilityLabel(Text(verbatim: L10n.text("files.home")))
            .accessibilityIdentifier("files.home")
            crumbs
        }
        .padding(.horizontal, PlatformTraits.isMac ? Spacing.medium : Spacing.small)
        .padding(.vertical, PlatformTraits.isMac ? Spacing.xSmall : 0)
        .background(RoundedRectangle(cornerRadius: Radius.medium, style: .continuous).fill(Palette.insetSurface))
        .padding(.horizontal, Spacing.medium)
        .padding(.bottom, Spacing.small)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("files.breadcrumbs")
        .nyaRecordsFrame("files.pathbar")
    }

    private var crumbs: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Spacing.xSmall) {
                    let all = model.breadcrumbs
                    ForEach(Array(all.enumerated()), id: \.element.id) { index, crumb in
                        if index > 0 {
                            Image(systemName: "chevron.compact.right").font(Typeface.caption).foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                        crumbButton(crumb, isLast: index == all.count - 1)
                    }
                }
                .padding(.trailing, Spacing.small)
            }
            .onChange(of: model.path) { _, path in
                if let path { proxy.scrollTo(path.identity, anchor: .trailing) }
            }
        }
    }

    private func crumbButton(_ crumb: Breadcrumb, isLast: Bool) -> some View {
        Button { model.go(to: crumb) } label: {
            HStack(spacing: Spacing.small) {
                if isLast { FileIcon(name: crumb.title, kind: .folder).frame(width: 14, height: 14) }
                Text(verbatim: crumb.title)
                    .font(Typeface.caption.weight(isLast ? .semibold : .regular))
                    .foregroundStyle(isLast ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
            }
            .padding(.horizontal, Spacing.small)
            .padding(.vertical, PlatformTraits.isMac ? Spacing.xSmall : 0)
            .modifier(PathBarTarget())
        }
        .buttonStyle(.borderless)
        .id(crumb.id)
        .accessibilityIdentifier("files.crumb.\(crumb.title)")
    }
}

/// A press target in the path bar: a slim line rather than a toolbar, as the Files app's own path, so 32 points high on iOS rather than
/// 44. The bar is one line of small text; at 44 it stood taller than the rows under it.
private struct PathBarTarget: ViewModifier {
    private var side: CGFloat? { PlatformTraits.isMac ? nil : 32 }

    func body(content: Content) -> some View {
        content.frame(minWidth: side, minHeight: side).contentShape(Rectangle())
    }
}

/// The keys of a focused file list: Return opens, Space looks and Space again stops looking, Escape stops a look or its fetch, and
/// moving the selection while looking looks at the next one, as in the Finder.
struct FileListKeys: ViewModifier {
    let model: FileBrowserModel

    func body(content: Content) -> some View {
        content
            .onKeyPress(.return) {
                model.openSelection()
                return .handled
            }
            .onKeyPress(.space) {
                model.toggleQuickLook()
                return .handled
            }
            .onKeyPress(.escape) {
                guard model.quickLook.state != nil else { return .ignored }
                model.quickLook.end()
                return .handled
            }
            .onChange(of: model.selection) { model.quickLookFollowsSelection() }
    }
}
