import SwiftUI

/// High-performance Finder-style breadcrumb path bar:
/// Back / Forward | Up | Home | trailing-aligned breadcrumbs with `•••` ancestor menu |
/// Filter (`⌘F`) | Go-to-Path (`⇧⌘G`) | Refresh (`⌘R`) | Upload | View Options.
struct FilePathBar: View {
    let model: FileBrowserModel
    let onUpload: () -> Void
    let onGoToPath: () -> Void
    @State private var hovered: String?

    var body: some View {
        HStack(spacing: 2) {
            #if os(macOS)
            barButton("files.back", help: "Back", action: model.goBack) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 10.5, weight: .semibold))
            }
            .disabled(!model.canGoBack)

            barButton("files.forward", help: "Forward", action: model.goForward) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10.5, weight: .semibold))
            }
            .disabled(!model.canGoForward)
            #endif

            barButton("files.up", help: "Enclosing Folder (⌘↑)", action: model.goUp) {
                Image(systemName: "chevron.up")
                    .font(.caption.weight(.semibold))
            }
            .disabled(model.isAtRoot)

            Divider().frame(height: 14)

            barButton("files.home", help: "Home Folder", action: model.goHome) {
                Image(systemName: "house.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            crumbs

            #if os(macOS)
            Divider().frame(height: 14)

            barButton("files.filter", help: "Filter Folder (⌘F)", action: {
                model.showFilterBar.toggle()
            }) {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(model.showFilterBar || !model.filterQuery.isEmpty ? Color.accentColor : Color.secondary)
            }

            barButton("files.goto", help: "Go to Folder… (⇧⌘G)", action: onGoToPath) {
                Image(systemName: "arrow.right.doc.on.clipboard")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }

            barButton("files.refresh", help: "Refresh (⌘R)", action: model.refresh) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }

            barButton("files.upload", help: "Upload Files…", action: onUpload) {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }

            optionsMenu
            #endif
        }
        .padding(.horizontal, 4)
        #if os(macOS)
        .padding(.vertical, 2)
        #endif
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.06))
        )
        .padding(.horizontal, 8)
        #if os(macOS)
        .padding(.top, 4)
        #endif
        .padding(.bottom, 4)
        .fixedSize(horizontal: false, vertical: true)
        .onHover { inside in
            if !inside { hovered = nil }
        }
    }

    #if os(macOS)
    private var optionsMenu: some View {
        Menu {
            Picker("Sort By", selection: Binding(
                get: { model.sort.key },
                set: { model.sort.key = $0 }
            )) {
                Text("Name").tag(FileSortKey.name)
                Text("Date Modified").tag(FileSortKey.modified)
                Text("Size").tag(FileSortKey.size)
            }
            Toggle("Ascending", isOn: Binding(
                get: { model.sort.ascending },
                set: { model.sort.ascending = $0 }
            ))
            Divider()
            Toggle("Show Hidden Files (⇧⌘.)", isOn: Binding(
                get: { model.showHidden },
                set: { model.showHidden = $0 }
            ))
            Divider()
            Button("Go to Folder… (⇧⌘G)", action: onGoToPath)
            Button("Copy Current Path") {
                model.clipboardService.copyText(model.resolvedPath)
                model.showToast("Copied folder path")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .focusEffectDisabled()
        .fixedSize()
        .padding(.horizontal, 5)
        .padding(.vertical, 3)
        .background {
            if hovered == "files.opts" {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.primary.opacity(0.08))
            }
        }
        .onHover { setHover("files.opts", $0) }
        .help("View Options")
    }
    #endif

    private func barButton(
        _ id: String,
        help: String,
        action: @escaping () -> Void,
        @ViewBuilder label: () -> some View
    ) -> some View {
        Button(action: action) {
            label()
                #if !os(macOS)
                .frame(minWidth: 32, minHeight: 32)
                #endif
                .contentShape(Rectangle())
        }
        .buttonStyle(PathBarButtonStyle(isHovered: hovered == id))
        .onHover { setHover(id, $0) }
        .help(help)
        #if os(macOS)
        .focusEffectDisabled()
        #endif
    }

    private func setHover(_ id: String, _ inside: Bool) {
        if inside {
            hovered = id
        } else if hovered == id {
            hovered = nil
        }
    }

    private var crumbs: some View {
        let all = model.breadcrumbs
        return CrumbsLayout {
            overflowMenu(all)
            ForEach(Array(all.enumerated()), id: \.element.id) { index, crumb in
                HStack(spacing: 0) {
                    if index > 0 {
                        Image(systemName: "chevron.compact.right")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    crumbButton(crumb, isLast: index == all.count - 1)
                }
            }
        }
        .clipped()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func overflowMenu(_ all: [FileBreadcrumb]) -> some View {
        Menu {
            ForEach(all.dropLast().reversed()) { crumb in
                Button(crumb.title) { model.go(to: crumb) }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        #if os(macOS)
        .menuStyle(.borderlessButton)
        .focusEffectDisabled()
        #endif
        .menuIndicator(.hidden)
        .tint(.secondary)
        .fixedSize()
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background {
            if hovered == "crumbs.more" {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.primary.opacity(0.08))
            }
        }
        .onHover { setHover("crumbs.more", $0) }
        .help("Parent Folders")
    }

    private func crumbButton(_ crumb: FileBreadcrumb, isLast: Bool) -> some View {
        let id = "crumb.\(crumb.id)"
        return Button {
            model.go(to: crumb)
        } label: {
            HStack(spacing: 4) {
                if isLast {
                    FileIcon(name: crumb.title, kind: .folder)
                        .frame(width: 14, height: 14)
                }
                Text(verbatim: crumb.title)
                    .font(.caption.weight(isLast ? .semibold : .regular))
                    .foregroundStyle(isLast ? Color.primary : Color.secondary)
                    .lineLimit(1)
            }
            #if !os(macOS)
            .frame(minHeight: 32)
            #endif
            .contentShape(Rectangle())
        }
        .buttonStyle(PathBarButtonStyle(isHovered: hovered == id))
        .onHover { setHover(id, $0) }
        #if os(macOS)
        .focusEffectDisabled()
        #endif
    }
}

private struct CrumbsLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.dropFirst().map { $0.sizeThatFits(.unspecified) }
        let natural = sizes.reduce(0) { $0 + $1.width }
        let height = subviews.map { $0.sizeThatFits(.unspecified).height }.max() ?? 0
        return CGSize(width: min(proposal.width ?? natural, natural), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let overflow = subviews.first else { return }
        let crumbs = Array(subviews.dropFirst())
        let sizes = crumbs.map { $0.sizeThatFits(.unspecified) }
        let more = overflow.sizeThatFits(.unspecified).width
        var shown = 0
        var used: CGFloat = 0
        for idx in crumbs.indices.reversed() {
            let room = bounds.width - (idx > 0 ? more : 0)
            guard shown == 0 || used + sizes[idx].width <= room else { break }
            used += sizes[idx].width
            shown += 1
        }
        let hidden = crumbs.count - shown
        let offscreen = CGPoint(x: bounds.maxX + 10_000, y: bounds.midY)
        var x = bounds.minX
        if hidden > 0 {
            overflow.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: .unspecified)
            x += more
        } else {
            overflow.place(at: offscreen, anchor: .leading, proposal: .zero)
        }
        for (idx, crumb) in crumbs.enumerated() {
            guard idx >= hidden else {
                crumb.place(at: offscreen, anchor: .leading, proposal: .zero)
                continue
            }
            let w = min(sizes[idx].width, max(0, bounds.maxX - x))
            crumb.place(
                at: CGPoint(x: x, y: bounds.midY),
                anchor: .leading,
                proposal: ProposedViewSize(width: w, height: nil)
            )
            x += w
        }
    }
}

private struct PathBarButtonStyle: ButtonStyle {
    let isHovered: Bool

    func makeBody(configuration: Configuration) -> some View {
        PathBarButtonBody(configuration: configuration, isHovered: isHovered)
    }
}

private struct PathBarButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let isHovered: Bool
    @Environment(\.isEnabled) private var isEnabled

    private var light: Double {
        guard isEnabled else { return 0 }
        return configuration.isPressed ? 0.16 : (isHovered ? 0.08 : 0)
    }

    var body: some View {
        configuration.label
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .opacity(isEnabled ? 1 : 0.4)
            .background {
                if light > 0 {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.primary.opacity(light))
                }
            }
            .contentShape(Rectangle())
            .animation(.easeOut(duration: 0.12), value: light)
    }
}
