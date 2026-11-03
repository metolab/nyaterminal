import DesignSystem
import SwiftUI

/// The first-connection confirmation, and the changed-key warning, which needs an extra step.
struct HostKeyDecisionView: View {
    let decision: HostKeyDecision
    let onAccept: () -> Void
    let onReject: () -> Void
    @State private var confirmedChange = false

    private var isChange: Bool {
        if case .changed = decision.kind { return true }
        return false
    }

    var body: some View {
        NavigationStack {
            Form {
                explanation
                keys
                if isChange { acknowledgement }
            }
            .nyaForm()
            .navigationTitle(isChange ? L10n.text("hostKey.changed.title") : L10n.text("hostKey.first.title"))
            .nyaDetailTitle()
            .toolbar { actions }
        }
        .nyaSheetSize(width: 520, height: isChange ? 480 : 380)
        .interactiveDismissDisabled()
        .accessibilityIdentifier(isChange ? "hostKey.changed" : "hostKey.first")
    }

    private var explanation: some View {
        Section {
            if isChange {
                InlineNotice(
                    severity: .failure,
                    title: L10n.text("hostKey.changed.warning"),
                    message: L10n.text("hostKey.changed.explanation")
                )
            } else {
                let target = decision.target
                Text(verbatim: L10n.text("hostKey.first.explanation \(target)"))
                    .accessibilityIdentifier("hostKey.explanation")
            }
        }
    }

    @ViewBuilder private var keys: some View {
        Section {
            if case .changed(let expected) = decision.kind {
                FingerprintCard(
                    caption: L10n.text("hostKey.expected"), algorithm: "",
                    fingerprint: expected, identifier: "hostKey.expectedFingerprint"
                )
            }
            FingerprintCard(
                caption: L10n.text("hostKey.presented"), algorithm: decision.presented.algorithm,
                fingerprint: decision.presented.fingerprint, identifier: "hostKey.fingerprint"
            )
        } footer: {
            Text(verbatim: L10n.text("hostKey.compareHint"))
        }
    }

    private var acknowledgement: some View {
        Section {
            Toggle(isOn: $confirmedChange) {
                Text(verbatim: L10n.text("hostKey.changed.acknowledge"))
            }
            .accessibilityIdentifier("hostKey.acknowledge")
        }
    }

    @ToolbarContentBuilder private var actions: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button(L10n.text("hostKey.reject"), action: onReject)
                .accessibilityIdentifier("hostKey.reject")
        }
        ToolbarItem(placement: .confirmationAction) {
            Button(isChange ? L10n.text("hostKey.changed.accept") : L10n.text("hostKey.first.accept"), action: onAccept)
                .disabled(isChange && !confirmedChange)
                .accessibilityIdentifier("hostKey.accept")
        }
    }
}
