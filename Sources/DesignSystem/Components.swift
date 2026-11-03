import SwiftUI

/// A small colored circle. It is decoration: put the meaning in the row's accessibility label.
public struct StatusDot: View {
    private let color: Color

    public init(color: Color) {
        self.color = color
    }

    public var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .accessibilityHidden(true)
    }
}

/// A short label on a muted surface, like a machine's name next to a row.
public struct Tag: View {
    private let text: String

    public init(_ text: String) {
        self.text = text
    }

    public var body: some View {
        // Primary, not secondary: secondary on this grey measured under 4.5:1 in the audit.
        Text(verbatim: text)
            .font(Typeface.caption)
            .padding(.horizontal, Spacing.small + Spacing.xSmall)
            .padding(.vertical, Spacing.xSmall)
            .background(Palette.tagSurface, in: RoundedRectangle(cornerRadius: Radius.small))
    }
}

/// A list row: a title, a muted subtitle, and whatever trails it. Wraps at large type sizes.
public struct TwoLineRow<Trailing: View>: View {
    private let title: String
    private let subtitle: String
    private let trailing: Trailing

    public init(title: String, subtitle: String, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing()
    }

    public var body: some View {
        HStack(spacing: Spacing.medium) {
            VStack(alignment: .leading, spacing: Spacing.xSmall) {
                Text(verbatim: title).font(Typeface.rowTitle)
                Text(verbatim: subtitle)
                    .font(Typeface.rowSubtitle)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: Spacing.small)
            trailing
        }
        .padding(.vertical, Spacing.xSmall)
    }
}

/// A sidebar section header: a muted title and a control at its end.
public struct SidebarHeader<Accessory: View>: View {
    private let title: String
    private let accessory: Accessory

    public init(title: String, @ViewBuilder accessory: () -> Accessory) {
        self.title = title
        self.accessory = accessory()
    }

    public var body: some View {
        HStack {
            Text(verbatim: title)
            Spacer()
            accessory
        }
    }
}

/// A small button in a sidebar header. A plus, unless told otherwise.
public struct SidebarAddButton: View {
    private let label: String
    private let identifier: String
    private let symbol: String
    private let action: () -> Void

    public init(label: String, identifier: String, symbol: String = "plus", action: @escaping () -> Void) {
        self.label = label
        self.identifier = identifier
        self.symbol = symbol
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Label { Text(verbatim: label) } icon: { Image(systemName: symbol) }
                .labelStyle(.iconOnly)
                .nyaTouchTarget()
        }
        .buttonStyle(.borderless)
        .help(label)
        .accessibilityIdentifier(identifier)
    }
}

/// The plus in a sidebar header when there is more than one way to add.
public struct SidebarAddMenu<Items: View>: View {
    private let label: String
    private let identifier: String
    private let items: Items

    public init(label: String, identifier: String, @ViewBuilder items: () -> Items) {
        self.label = label
        self.identifier = identifier
        self.items = items()
    }

    public var body: some View {
        Menu {
            items
        } label: {
            Label { Text(verbatim: label) } icon: { Image(systemName: "plus") }
                .labelStyle(.iconOnly)
                .nyaTouchTarget()
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(label)
        .accessibilityIdentifier(identifier)
    }
}

/// A notice inside a screen, for something the user should know but need not act on at once.
public struct InlineNotice<Actions: View>: View {
    public enum Severity { case info, success, warning, failure }

    private let severity: Severity
    private let title: String
    private let message: String?
    private let actions: Actions

    public init(
        severity: Severity, title: String, message: String? = nil, @ViewBuilder actions: () -> Actions
    ) {
        self.severity = severity
        self.title = title
        self.message = message
        self.actions = actions()
    }

    private var symbol: String {
        switch severity {
        case .info: "info.circle.fill"
        case .success: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .failure: "xmark.octagon.fill"
        }
    }

    private var color: Color {
        switch severity {
        case .info: .accentColor
        case .success: Palette.success
        case .warning: Palette.warning
        case .failure: Palette.failure
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Spacing.medium) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.medium) {
                Image(systemName: symbol).foregroundStyle(color).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Spacing.xSmall) {
                    Text(verbatim: title).font(Typeface.sectionTitle)
                    if let message {
                        Text(verbatim: message)
                            .font(Typeface.rowSubtitle)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
            actions
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Spacing.medium)
        .background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: Radius.medium))
        .accessibilityElement(children: .contain)
    }
}

public extension InlineNotice where Actions == EmptyView {
    init(severity: Severity, title: String, message: String? = nil) {
        self.init(severity: severity, title: title, message: message) { EmptyView() }
    }
}
