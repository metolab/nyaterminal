import DesignSystem
import HostLink
import SwiftUI

/// The test's stages and result, as form rows, and the host key decision if one comes up.
struct ConnectionTestSection: View {
    let test: ConnectionTestModel
    let onStart: () -> Void

    var body: some View {
        Section {
            startButton
            ForEach(test.stages) { state in
                StepRow(title: state.stage.title, detail: state.detail, status: state.status)
                    .accessibilityIdentifier("test.stage.\(state.stage.rawValue)")
            }
            outcomeRow
        } header: {
            Text(verbatim: L10n.text("test.title"))
        }
    }

    @ViewBuilder private var startButton: some View {
        if test.isRunning {
            Button(L10n.text("test.cancel"), role: .cancel) { test.cancel() }
                .accessibilityIdentifier("test.cancel")
        } else {
            Button(L10n.text("test.start"), action: onStart)
                .accessibilityIdentifier("test.start")
        }
    }

    @ViewBuilder private var outcomeRow: some View {
        switch test.outcome {
        case .idle, .running:
            EmptyView()
        case .passed(let report):
            InlineNotice(severity: .success, title: L10n.text("test.passed"), message: passedDetail(report))
                .accessibilityIdentifier("test.result.passed")
        case .failed(let error):
            failureNotice(error)
        }
    }

    private func passedDetail(_ report: ConnectionProbeReport) -> String {
        let home = report.home
        return L10n.text("test.passed.home \(home)")
    }

    private func failureNotice(_ error: HostLinkError) -> some View {
        let text = ConnectionFailureText(error)
        let message = [text.advice, text.detail].compactMap { $0 }.joined(separator: "\n")
        return InlineNotice(severity: .failure, title: text.summary, message: message) {
            if let failure = test.trustFailure {
                Text(verbatim: failure).font(Typeface.caption)
            }
            if hasPendingDecision(error) && test.decision == nil {
                Button(L10n.text("test.reviewKey"), action: onStart)
                    .accessibilityIdentifier("test.reviewKey")
            }
        }
        .accessibilityIdentifier("test.result.failed")
    }

    private func hasPendingDecision(_ error: HostLinkError) -> Bool {
        switch error {
        case .hostKeyUnknown, .hostKeyChanged: true
        default: false
        }
    }
}

extension View {
    /// Asks about a host key when the test needs it. Goes on the form, not on a section inside it,
    /// because a list's rows are built lazily and a sheet attached there may never come up.
    func hostKeyDecisionSheet(test: ConnectionTestModel) -> some View {
        modifier(HostKeyDecisionSheet(test: test))
    }
}

private struct HostKeyDecisionSheet: ViewModifier {
    @Bindable var test: ConnectionTestModel

    func body(content: Content) -> some View {
        content.sheet(item: $test.decision) { decision in
            HostKeyDecisionView(
                decision: decision,
                onAccept: { Task { await test.acceptDecision() } },
                onReject: { test.rejectDecision() }
            )
        }
    }
}
