import SwiftUI

/// Where one step of a longer operation stands.
public enum StepStatus: Hashable, Sendable {
    case pending, running, passed, warning, failed, skipped
}

/// One line of a step list: an icon that tells the status, a title and an optional detail.
public struct StepRow: View {
    private let title: String
    private let detail: String?
    private let status: StepStatus

    public init(title: String, detail: String? = nil, status: StepStatus) {
        self.title = title
        self.detail = detail
        self.status = status
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.medium) {
            icon.frame(minWidth: 18)
            VStack(alignment: .leading, spacing: Spacing.xSmall) {
                Text(verbatim: title)
                    .foregroundStyle(status == .pending || status == .skipped ? .secondary : .primary)
                if let detail {
                    Text(verbatim: detail)
                        .font(Typeface.rowSubtitle)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: "\(title), \(statusName)"))
        .accessibilityValue(detail.map { Text(verbatim: $0) } ?? Text(verbatim: ""))
    }

    @ViewBuilder private var icon: some View {
        switch status {
        case .pending: symbol("circle", .secondary)
        case .running: ProgressView().controlSize(.small)
        case .passed: symbol("checkmark.circle.fill", Palette.success)
        case .warning: symbol("exclamationmark.triangle.fill", Palette.warning)
        case .failed: symbol("xmark.circle.fill", Palette.failure)
        case .skipped: symbol("minus.circle", .secondary)
        }
    }

    private func symbol(_ name: String, _ color: Color) -> some View {
        Image(systemName: name).foregroundStyle(color).accessibilityHidden(true)
    }

    private var statusName: String {
        switch status {
        case .pending: L10n.text("step.status.pending")
        case .running: L10n.text("step.status.running")
        case .passed: L10n.text("step.status.passed")
        case .warning: L10n.text("step.status.warning")
        case .failed: L10n.text("step.status.failed")
        case .skipped: L10n.text("step.status.skipped")
        }
    }
}
