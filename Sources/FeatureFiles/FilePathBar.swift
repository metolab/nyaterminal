import DesignSystem
import SwiftUI

/// Where the browser is, as a path bar: up, then home and every folder down to here, the last the folder itself. Each is a button
/// that lights under the pointer and darkens as it is pressed, as a Mac's toolbar buttons do: with none of that, nothing said what
/// could be pressed. Home stays put outside the part that scrolls, since a long path scrolls to its end.
struct FilePathBar: View {
    let model: FileBrowserModel
    /// The one item under the pointer, for the whole bar. Each item's own would stay lit when it is made anew under the pointer, as
    /// the crumbs are when a press changes the path, since it never hears the pointer leave (`SidebarHover` has the same reason).
    @State private var hovered: String?

    private var isAtRoot: Bool { model.path?.value == "/" || model.path == nil }

    var body: some View {
        HStack(spacing: Spacing.xSmall) {
            barButton("files.up", help: L10n.text("files.up"), action: model.goUp) {
                Image(systemName: "chevron.up").font(Typeface.caption.weight(.semibold))
            }
            .disabled(isAtRoot)
            Divider().frame(height: 14)
            barButton("files.home", help: L10n.text("files.home"), action: model.goHome) {
                Image(systemName: "house.fill").font(Typeface.caption).foregroundStyle(.secondary)
            }
            crumbs
        }
        .padding(.horizontal, Spacing.small)
        .padding(.vertical, PlatformTraits.isMac ? Spacing.xSmall : 0)
        .background(RoundedRectangle(cornerRadius: Radius.medium, style: .continuous).fill(Palette.insetSurface))
        .padding(.horizontal, Spacing.medium)
        // On a Mac it is the panel's top line, under the window's own, with no header above it.
        .padding(.top, PlatformTraits.isMac ? Spacing.small : 0)
        .padding(.bottom, Spacing.small)
        .fixedSize(horizontal: false, vertical: true)
        .onHover { inside in if !inside { hovered = nil } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("files.breadcrumbs")
        .nyaRecordsFrame("files.pathbar")
    }

    private func barButton(
        _ identifier: String, help: String, action: @escaping () -> Void, @ViewBuilder label: () -> some View
    ) -> some View {
        Button(action: action) { label().modifier(PathBarTarget()) }
            .buttonStyle(PathBarButtonStyle(isHovered: hovered == identifier))
            .onHover { inside in hover(identifier, inside) }
            .help(help)
            .accessibilityLabel(Text(verbatim: help))
            .accessibilityIdentifier(identifier)
            .nyaRecordsFrame(identifier)
    }

    private func hover(_ identifier: String, _ inside: Bool) {
        if inside {
            hovered = identifier
        } else if hovered == identifier {
            hovered = nil
        }
    }

    /// The folder shown and as many of its parents as fit, laid out from the end; before them, when some do not fit, a menu of the
    /// whole path, as the Finder's path bar keeps the end of a long one. It scrolled before, and showed the path from its start,
    /// with the folder itself cut at the panel's edge.
    private var crumbs: some View {
        let all = model.breadcrumbs
        return CrumbsLayout {
            overflow(all)
            ForEach(Array(all.enumerated()), id: \.element.id) { index, crumb in
                HStack(spacing: 0) {
                    if index > 0 {
                        Image(systemName: "chevron.compact.right").font(Typeface.caption).foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    crumbButton(crumb, isLast: index == all.count - 1)
                }
            }
        }
        .clipped()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Every folder of the path but the last, deepest first, to go to one that does not fit.
    private func overflow(_ all: [Breadcrumb]) -> some View {
        Menu {
            ForEach(all.dropLast().reversed()) { crumb in
                Button(crumb.title) { model.go(to: crumb) }
            }
        } label: {
            Image(systemName: "ellipsis").font(Typeface.caption.weight(.semibold)).foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        // Grey as the path is: a borderless menu takes the window's tint, a link's blue.
        .tint(.secondary)
        .fixedSize()
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background {
            if hovered == "files.crumbs.more" {
                RoundedRectangle(cornerRadius: Radius.small + 1, style: .continuous).fill(Color.primary.opacity(0.08))
            }
        }
        .onHover { inside in hover("files.crumbs.more", inside) }
        .help(L10n.text("files.path"))
        .accessibilityLabel(Text(verbatim: L10n.text("files.path")))
        .accessibilityIdentifier("files.crumbs.more")
    }

    private func crumbButton(_ crumb: Breadcrumb, isLast: Bool) -> some View {
        let identifier = "files.crumb.\(crumb.title)"
        return Button { model.go(to: crumb) } label: {
            HStack(spacing: Spacing.small) {
                if isLast { FileIcon(name: crumb.title, kind: .folder).frame(width: 14, height: 14) }
                Text(verbatim: crumb.title)
                    .font(Typeface.caption.weight(isLast ? .semibold : .regular))
                    .foregroundStyle(isLast ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
            }
            .modifier(PathBarTarget())
        }
        .buttonStyle(PathBarButtonStyle(isHovered: hovered == identifier))
        .onHover { inside in hover(identifier, inside) }
        .id(crumb.id)
        .accessibilityIdentifier(identifier)
        .nyaRecordsFrame(identifier)
    }
}

/// The crumbs from their end: the last always, then each before it while there is room, and before them the overflow (the first
/// view) only when some did not fit. What does not fit is put out of sight, where the bar clips it.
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
        for index in crumbs.indices.reversed() {
            // Any left out need the overflow before the rest.
            let room = bounds.width - (index > 0 ? more : 0)
            guard shown == 0 || used + sizes[index].width <= room else { break }
            used += sizes[index].width
            shown += 1
        }
        let hidden = crumbs.count - shown
        let away = CGPoint(x: bounds.maxX + 10_000, y: bounds.midY)
        var x = bounds.minX
        if hidden > 0 {
            overflow.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: .unspecified)
            x += more
        } else {
            overflow.place(at: away, anchor: .leading, proposal: .zero)
        }
        for (index, crumb) in crumbs.enumerated() {
            guard index >= hidden else {
                crumb.place(at: away, anchor: .leading, proposal: .zero)
                continue
            }
            // The last, alone and still too wide, takes what there is, its name cut.
            let width = min(sizes[index].width, max(0, bounds.maxX - x))
            let place = CGPoint(x: x, y: bounds.midY)
            crumb.place(at: place, anchor: .leading, proposal: ProposedViewSize(width: width, height: nil))
            x += width
        }
    }
}

/// A path bar item: room around its label, a light behind it under the pointer and a darker one while pressed. Nothing at rest, so
/// the bar reads as a path and not a row of buttons. Disabled, nothing at all.
private struct PathBarButtonStyle: ButtonStyle {
    let isHovered: Bool

    func makeBody(configuration: Configuration) -> some View {
        PathBarButton(configuration: configuration, isHovered: isHovered)
    }
}

private struct PathBarButton: View {
    let configuration: ButtonStyleConfiguration
    let isHovered: Bool
    @Environment(\.isEnabled) private var isEnabled

    private var light: Double {
        guard isEnabled else { return 0 }
        return configuration.isPressed ? 0.16 : isHovered ? 0.08 : 0
    }

    var body: some View {
        configuration.label
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .opacity(isEnabled ? 1 : 0.4)
            .background {
                if light > 0 {
                    RoundedRectangle(cornerRadius: Radius.small + 1, style: .continuous)
                        .fill(Color.primary.opacity(light))
                        // Where the light is, for a scripted run's pointer to find.
                        .nyaRecordsFrame("files.pathbar.lit")
                }
            }
            .contentShape(Rectangle())
            .animation(.easeOut(duration: 0.12), value: light)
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
