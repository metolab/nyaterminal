import DesignSystem
import Domain
import SwiftUI

/// Type to jump anywhere in the fleet: workspaces, panes and machines, each under its own heading. It keeps its size whatever it
/// finds, so that typing never makes it jump, and finding nothing is a quiet line where the results were.
struct SwitcherSheet: View {
    @Bindable var switcher: SwitcherModel
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            field
            Divider()
            results.frame(maxWidth: .infinity, maxHeight: .infinity)
            if PlatformTraits.isMac {
                Divider()
                SwitcherKeyHints()
            }
        }
        .nyaSheetSize(width: 560, height: 420)
        .onAppear { isFocused = true }
    }

    private var field: some View {
        HStack(spacing: Spacing.medium + 2) {
            Image(systemName: "magnifyingglass")
                .font(.title3)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(L10n.text("switcher.placeholder"), text: $switcher.query)
                .textFieldStyle(.plain)
                .font(.title3)
                .focused($isFocused)
                .nyaPlainEntry()
                .onSubmit { switcher.confirmHighlighted() }
                .onKeyPress(.upArrow) {
                    switcher.moveHighlight(by: -1)
                    return .handled
                }
                .onKeyPress(.downArrow) {
                    switcher.moveHighlight(by: 1)
                    return .handled
                }
                .onKeyPress(.escape) {
                    switcher.cancel()
                    return .handled
                }
                .accessibilityIdentifier("switcher.field")
            if !switcher.query.isEmpty {
                Button {
                    switcher.query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text(verbatim: L10n.text("switcher.clear")))
            }
        }
        .padding(.horizontal, Spacing.large)
        .padding(.vertical, Spacing.medium + 6)
    }

    @ViewBuilder private var results: some View {
        let entries = switcher.entries
        if entries.isEmpty {
            VStack(spacing: Spacing.small) {
                Text(verbatim: L10n.text("switcher.noResults \(switcher.query)"))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                Text(verbatim: L10n.text("switcher.noResults.hint"))
                    .font(Typeface.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(Spacing.large)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .transition(.opacity)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("switcher.empty")
        } else {
            list(entries)
        }
    }

    private func list(_ entries: [SwitcherModel.Entry]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                        if index == 0 || entries[index - 1].destination.rank != entry.destination.rank {
                            SwitcherGroupHeader(destination: entry.destination, isFirst: index == 0)
                        }
                        SwitcherRow(entry: entry, isHighlighted: index == switcher.highlighted) {
                            switcher.choose(entry)
                        }
                        .id(index)
                    }
                }
                .padding(.horizontal, Spacing.medium)
                .padding(.bottom, Spacing.medium)
            }
            .onChange(of: switcher.highlighted) { _, new in proxy.scrollTo(new) }
        }
    }
}

private struct SwitcherGroupHeader: View {
    let destination: SwitcherModel.Entry.Destination
    let isFirst: Bool

    private var title: String {
        switch destination {
        case .workspace: L10n.text("switcher.group.workspaces")
        case .pane: L10n.text("switcher.group.panes")
        case .machine: L10n.text("switcher.group.machines")
        }
    }

    var body: some View {
        Text(verbatim: title)
            .font(Typeface.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, Spacing.medium)
            .padding(.top, isFirst ? Spacing.medium : Spacing.medium + 4)
            .padding(.bottom, Spacing.xSmall)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct SwitcherRow: View {
    let entry: SwitcherModel.Entry
    let isHighlighted: Bool
    let choose: () -> Void
    @State private var isHovering = false

    private var symbol: String {
        switch entry.destination {
        case .workspace: "square.grid.2x2"
        case .pane: "terminal"
        case .machine: "server.rack"
        }
    }

    var body: some View {
        Button(action: choose) {
            HStack(spacing: Spacing.medium + 2) {
                Image(systemName: symbol)
                    .font(.body)
                    .foregroundStyle(isHighlighted ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                    .frame(width: 22)
                    .accessibilityHidden(true)
                Text(verbatim: entry.title)
                    .lineLimit(1)
                    .foregroundStyle(isHighlighted ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                Spacer(minLength: Spacing.medium)
                if !entry.subtitle.isEmpty {
                    Text(verbatim: entry.subtitle)
                        .font(Typeface.caption)
                        .lineLimit(1)
                        .foregroundStyle(
                            isHighlighted ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary)
                        )
                }
                if let status = entry.status { AgentStatusGlyph(status: status) }
            }
            .padding(.horizontal, Spacing.medium)
            .padding(.vertical, Spacing.small + 2)
            .background {
                RoundedRectangle(cornerRadius: Radius.medium - 2, style: .continuous)
                    .fill(isHighlighted ? AnyShapeStyle(Color.accentColor)
                        : AnyShapeStyle(Color.primary.opacity(isHovering ? 0.06 : 0)))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: entry.title))
        .accessibilityValue(Text(verbatim: entry.subtitle))
        .accessibilityAddTraits(isHighlighted ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("switcher.row.\(entry.title)")
    }
}

/// What the keys do, as a Mac's own pickers say at their foot.
private struct SwitcherKeyHints: View {
    var body: some View {
        HStack(spacing: Spacing.large) {
            hint("↑↓", L10n.text("switcher.hint.move"))
            hint("↩", L10n.text("switcher.hint.open"))
            hint("esc", L10n.text("switcher.hint.close"))
            Spacer()
        }
        .font(Typeface.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, Spacing.large)
        .padding(.vertical, Spacing.medium)
        .accessibilityHidden(true)
    }

    private func hint(_ key: String, _ text: String) -> some View {
        HStack(spacing: Spacing.small) {
            Text(verbatim: key)
                .font(Typeface.caption.monospaced().weight(.medium))
                .padding(.horizontal, Spacing.small)
                .padding(.vertical, 1)
                .background(RoundedRectangle(cornerRadius: Radius.small).fill(Palette.tagSurface))
            Text(verbatim: text)
        }
    }
}
