import DesignSystem
import Domain
import SwiftUI
import Transfers

/// The machine's transfers, under its files. Each with its own progress and way out.
struct TransferListPanel: View {
    let hub: FilesHub
    let machine: MachineID

    private var records: [TransferRecord] { hub.transfers(on: machine) }

    var body: some View {
        if !records.isEmpty {
            VStack(spacing: 0) {
                Divider()
                header
                ScrollView {
                    LazyVStack(spacing: Spacing.small) {
                        ForEach(records) { record in
                            TransferRow(record: record, hub: hub)
                        }
                    }
                    .padding(.horizontal, Spacing.medium)
                    .padding(.bottom, Spacing.small)
                }
                .frame(maxHeight: 180)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("files.transfers")
        }
    }

    private var header: some View {
        HStack {
            Text(verbatim: L10n.text("transfers.title")).font(Typeface.sectionTitle)
            Spacer()
            Button(L10n.text("transfers.clear")) { hub.clearFinished(on: machine) }
                .buttonStyle(.borderless)
                .disabled(!records.contains(where: \.state.isFinal))
                .accessibilityIdentifier("transfers.clear")
        }
        .padding(.horizontal, Spacing.medium)
        .padding(.vertical, Spacing.small)
    }
}

struct TransferRow: View {
    let record: TransferRecord
    let hub: FilesHub
    @State private var appliesToRest = false

    private var name: String { SafeName.display(record.request.name) }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xSmall) {
            HStack(spacing: Spacing.small) {
                Image(systemName: record.request.isUpload ? "arrow.up.circle" : "arrow.down.circle")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(verbatim: name).lineLimit(1).truncationMode(.middle)
                Spacer()
                actions
            }
            if case .running = record.state { progressBar }
            if case .reconnecting = record.state { progressBar }
            Text(verbatim: statusLine)
                .font(Typeface.caption)
                .foregroundStyle(isFailure ? AnyShapeStyle(Palette.failure) : AnyShapeStyle(.secondary))
                .lineLimit(2)
                .accessibilityIdentifier("transfer.status.\(name)")
                .accessibilityValue(Text(verbatim: stateIdentifier))
            if case .waitingForDecision(let conflict) = record.state { conflictChoices(conflict) }
        }
        .padding(Spacing.small)
        .background(Palette.insetSurface, in: RoundedRectangle(cornerRadius: Radius.small))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("transfer.\(name)")
    }

    private var progressBar: some View {
        Group {
            if let fraction = record.progress.fraction {
                ProgressView(value: fraction)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
        }
        .accessibilityIdentifier("transfer.progress.\(name)")
    }

    @ViewBuilder private var actions: some View {
        if record.state.isFinal {
            if record.state != .finished {
                Button(L10n.text("transfers.retry")) { hub.retry(record) }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("transfer.retry.\(name)")
            }
            if record.state == .finished, !record.request.isUpload, let result = record.lastResult {
                ShareLink(item: URL(fileURLWithPath: result)) {
                    Label {
                        Text(verbatim: L10n.text("transfers.share"))
                    } icon: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .labelStyle(.iconOnly)
                    .nyaTouchTarget()
                }
                .accessibilityIdentifier("transfer.share.\(name)")
            }
        } else {
            Button {
                hub.cancel(record)
            } label: {
                Label { Text(verbatim: L10n.text("transfers.cancel")) } icon: { Image(systemName: "xmark.circle.fill") }
                    .labelStyle(.iconOnly)
                    .nyaTouchTarget()
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("transfer.cancel.\(name)")
        }
    }

    private func conflictChoices(_ conflict: TransferConflict) -> some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            Toggle(isOn: $appliesToRest) { Text(verbatim: L10n.text("transfers.conflict.all")) }
                .accessibilityIdentifier("transfer.conflict.all")
            HStack(spacing: Spacing.medium) {
                Button(L10n.text("transfers.conflict.skip")) { answer(.skip) }
                    .accessibilityIdentifier("transfer.conflict.skip")
                if !conflict.targetIsDirectory {
                    Button(L10n.text("transfers.conflict.overwrite")) { answer(.overwrite) }
                        .accessibilityIdentifier("transfer.conflict.overwrite")
                }
                Button(L10n.text("transfers.conflict.keepBoth")) { answer(.keepBoth) }
                    .accessibilityIdentifier("transfer.conflict.keepBoth")
            }
            .buttonStyle(.bordered)
            // The system tint's text on its own pale fill measured about 3:1. This reads at 4.5 or better in both appearances.
            .tint(Palette.linkText)
            .controlSize(.small)
        }
    }

    private func answer(_ decision: ConflictDecision) {
        hub.resolve(record, ConflictAnswer(decision: decision, appliesToRest: appliesToRest))
    }

    private var isFailure: Bool {
        if case .failed = record.state { return true }
        return false
    }

    /// What the UI test reads.
    private var stateIdentifier: String {
        switch record.state {
        case .queued: "queued"
        case .scanning: "scanning"
        case .running: "running"
        case .waitingForDecision: "conflict"
        case .reconnecting: "reconnecting"
        case .finished: "finished"
        case .failed: "failed"
        case .cancelled: "cancelled"
        }
    }

    private var statusLine: String {
        TransferWording.status(of: record)
    }
}

enum TransferWording {
    static func status(of record: TransferRecord) -> String {
        switch record.state {
        case .queued: L10n.text("transfers.queued")
        case .scanning: L10n.text("transfers.scanning")
        case .running: running(record)
        case .waitingForDecision(let conflict): conflicted(conflict)
        case .reconnecting(let attempt): reconnecting(attempt)
        case .finished: finished(record)
        case .failed(let failure): failed(failure)
        case .cancelled: L10n.text("transfers.cancelled")
        }
    }

    private static func conflicted(_ conflict: TransferConflict) -> String {
        let name = SafeName.display((conflict.target as NSString).lastPathComponent)
        return L10n.text("transfers.conflict \(name)")
    }

    private static func reconnecting(_ attempt: Int) -> String {
        let text = String(attempt)
        return L10n.text("transfers.reconnecting \(text)")
    }

    private static func bytes(_ count: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: .file)
    }

    private static func running(_ record: TransferRecord) -> String {
        let done = bytes(record.progress.bytesDone)
        let total = bytes(record.progress.bytesTotal ?? 0)
        guard let files = record.progress.filesTotal, files > 1 else { return "\(done) / \(total)" }
        return "\(done) / \(total) · \(record.progress.filesDone) / \(files)"
    }

    private static func finished(_ record: TransferRecord) -> String {
        let total = bytes(record.progress.bytesTotal ?? 0)
        let done = L10n.text("transfers.finished \(total)")
        guard record.noteCount > 0 else { return done }
        let count = String(record.noteCount)
        let leftOut = L10n.text("transfers.leftOut \(count)")
        return "\(done) · \(leftOut)"
    }

    private static func failed(_ failure: TransferFailure) -> String {
        switch failure {
        case .disconnected: return L10n.text("transfers.failed.disconnected")
        case .machineUnavailable: return L10n.text("transfers.failed.machine")
        case .tooManyEntries(let limit):
            let text = String(limit)
            return L10n.text("transfers.failed.tooMany \(text)")
        case .other(let why): return SafeName.display(why)
        case .permissionDenied(let path), .notFound(let path), .noSpace(let path), .refusedName(let path),
            .targetExists(let path):
            return failedAt(failure, SafeName.display(path))
        }
    }

    private static func failedAt(_ failure: TransferFailure, _ path: String) -> String {
        switch failure {
        case .permissionDenied: L10n.text("transfers.failed.permission \(path)")
        case .notFound: L10n.text("transfers.failed.gone \(path)")
        case .noSpace: L10n.text("transfers.failed.space \(path)")
        case .refusedName: L10n.text("transfers.failed.name \(path)")
        default: L10n.text("transfers.failed.exists \(path)")
        }
    }
}
